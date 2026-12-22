///|
/// The session file surface: upload staging, sources, workspace tree/file/diff, artifacts
/// and the host capability probe.
///
/// Every byte-write and every path operation lives in `console/launcher` (`files.mbt`);
/// this package only validates the HTTP shape, maps errors to statuses, streams request
/// bodies into the staging store and serves the launcher's bounded reads. The console
/// server therefore stays read-only under `scripts/check-console-security.sh`.
///
/// Status rules shared by the handlers:
/// - 400 malformed body, invalid id, invalid relative path, invalid `download` flag,
///   unknown/pending/expired source upload, unsupported `sources` kind;
/// - 404 unknown session, upload, source, artifact or workspace file, missing diff;
/// - 409 conflict: duplicate source target, completed/expired upload, count limits;
/// - 413 byte limits: upload overflow, preview too large, source/artifact byte total;
/// - 415 a preview whose type is not text/raster (or an upload content type that is not
///   `application/octet-stream`).
///
/// Upload errors after the streaming phase starts remove the staging directory (best
/// effort) so a retry begins a fresh upload; pre-flight refusals (unknown/complete/expired
/// id, 415 content type) leave staging untouched. A failed `POST /api/sessions` keeps the
/// staging uploads for retry; a successful start consumes them.

///|
/// Whether this console can host session files: the socket launcher shares the state root
/// with the session containers, and Kubernetes shares it only through an explicit state
/// claim (`LIMES_LAUNCHER_STATE_PVC`). The legacy host-CLI local launcher and the
/// read-only no-launcher mode report false.
fn files_available(config : @core.Config) -> Bool {
  match config.launcher.backend {
    @core.LauncherBackend::Socket => true
    @core.LauncherBackend::K8s =>
      match config.launcher.state_pvc {
        Some(_) => true
        None => false
      }
    _ => false
  }
}

///|
/// The 400 message when a files request arrives on a console whose launcher cannot share
/// the state root with a session.
fn files_unavailable_message(config : @core.Config) -> String {
  match config.launcher.backend {
    @core.LauncherBackend::K8s =>
      "file sources need the shared session-storage claim (LIMES_LAUNCHER_STATE_PVC) on Kubernetes; this console has none"
    @core.LauncherBackend::Local =>
      "file sources are not available on this console: the legacy local launcher has no shared state root; use LIMES_LAUNCHER=socket (or Kubernetes with LIMES_LAUNCHER_STATE_PVC)"
    _ =>
      "file sources are not available on this console: no launcher is configured (LIMES_LAUNCHER=none); use LIMES_LAUNCHER=socket (or Kubernetes with LIMES_LAUNCHER_STATE_PVC)"
  }
}

///|
/// Validate an upload id segment (`up_` + 24 lowercase hex). The launcher generates ids
/// and validates them again; a malformed one is a 400 before any filesystem call.
fn check_upload_id(value : String) -> Result[Unit, ApiError] {
  if @launcher.is_valid_upload_id(value) {
    Ok(())
  } else {
    Err(
      api_error(
        400,
        "upload id " +
        rust_quote(value) +
        " is invalid: expected up_ followed by 24 lowercase hex characters",
      ),
    )
  }
}

///|
/// Validate a source id segment (`src_` + 24 lowercase hex).
fn check_source_id(value : String) -> Result[Unit, ApiError] {
  if @launcher.is_valid_source_id(value) {
    Ok(())
  } else {
    Err(
      api_error(
        400,
        "source id " +
        rust_quote(value) +
        " is invalid: expected src_ followed by 24 lowercase hex characters",
      ),
    )
  }
}

///|
/// Validate an artifact id segment (`art_` + 24 lowercase hex).
fn check_artifact_id(value : String) -> Result[Unit, ApiError] {
  if @launcher.is_valid_artifact_id(value) {
    Ok(())
  } else {
    Err(
      api_error(
        400,
        "artifact id " +
        rust_quote(value) +
        " is invalid: expected art_ followed by 24 lowercase hex characters",
      ),
    )
  }
}

///|
/// The file-store limits from the process environment (`LIMES_MAX_*`,
/// `LIMES_UPLOAD_TTL_SECONDS`). An invalid operator knob is a loud 500 naming the
/// variable; it is never silently replaced by a default.
fn file_limits() -> Result[@launcher.FileLimits, ApiError] {
  match @launcher.FileLimits::from_env_default() {
    Ok(value) => Ok(value)
    Err(error) =>
      Err(api_error(500, "could not read the file-store limits: " + error))
  }
}

///|
/// Map a launcher `validate_sources` error to the HTTP status the contract asks for:
/// duplicate targets and count limits are 409, byte totals are 413, an unknown upload or
/// a bad name is a 400 validation error, anything else is a 500.
fn map_source_validation_error(error : String) -> ApiError {
  if @launcher.is_conflict_error(error) {
    api_error(409, error)
  } else if @launcher.is_too_large_error(error) {
    api_error(413, error)
  } else if @launcher.is_not_found_error(error) ||
    @launcher.is_invalid_path_error(error) ||
    error.contains("expired") ||
    error.contains("not complete") {
    api_error(400, error)
  } else {
    api_error(500, error)
  }
}

///|
/// Map a launcher `materialize_sources` error: a target that already exists is a 409
/// conflict, anything else is a 500 (the caller rolls back and audits `attach` false).
fn map_materialize_error(error : String) -> ApiError {
  if @launcher.is_conflict_error(error) {
    api_error(409, "could not attach the files: " + error)
  } else if @launcher.is_too_large_error(error) {
    api_error(413, "could not attach the files: " + error)
  } else if @launcher.is_invalid_path_error(error) {
    api_error(400, "could not attach the files: " + error)
  } else {
    api_error(500, "could not attach the files: " + error)
  }
}

///|
/// The contract's preview refusal message (distinct from the launcher's marker text so the
/// HTTP wording stays stable).
const PREVIEW_UNSUPPORTED : String = "preview is not available for this file type; use download"

///|
/// The contract's too-large preview message.
const PREVIEW_TOO_LARGE : String = "file is too large to preview; download it"

///|
/// Map a launcher preview error to the contract's statuses: unsupported type 415,
/// oversized preview 413, missing file 404, bad path 400, anything else 500.
fn map_preview_error(error : String) -> ApiError {
  if @launcher.is_preview_unsupported(error) {
    api_error(415, PREVIEW_UNSUPPORTED)
  } else if @launcher.is_preview_too_large(error) {
    api_error(413, PREVIEW_TOO_LARGE)
  } else if @launcher.is_not_found_error(error) {
    api_error(404, error)
  } else if @launcher.is_invalid_path_error(error) {
    api_error(400, error)
  } else {
    api_error(500, "could not preview the file: " + error)
  }
}

///|
/// Map a `workspace_tree` / stat / read error: missing roots or files are 404, a bad or
/// symlinked path is 400, an oversized download is 413, I/O failures are 500.
fn map_workspace_error(error : String) -> ApiError {
  if @launcher.is_not_found_error(error) {
    api_error(404, error)
  } else if @launcher.is_invalid_path_error(error) {
    api_error(400, error)
  } else if @launcher.is_too_large_error(error) {
    api_error(413, error)
  } else {
    api_error(500, "could not read the workspace: " + error)
  }
}

///|
/// Map an `upload_begin` error that survived the handler's own pre-checks: the launcher's
/// stable prefixes decide the status (conflict 409, byte limit 413, bad name 400).
fn map_upload_begin_error(error : String) -> ApiError {
  if @launcher.is_conflict_error(error) {
    api_error(409, error)
  } else if @launcher.is_too_large_error(error) {
    api_error(413, error)
  } else if @launcher.is_invalid_path_error(error) ||
    error.contains("sha256") ||
    error.contains("negative") {
    api_error(400, error)
  } else {
    api_error(500, "could not stage the upload: " + error)
  }
}

///|
/// Map an `upload_append` error: an expired upload is 409, a byte limit 413, anything
/// else a 500 (the handler already enforced `received <= size`).
fn map_upload_append_error(error : String) -> ApiError {
  if @launcher.is_too_large_error(error) {
    api_error(413, error)
  } else if error.contains("expired") {
    api_error(409, error)
  } else if @launcher.is_conflict_error(error) {
    api_error(409, error)
  } else if @launcher.is_not_found_error(error) {
    api_error(404, error)
  } else {
    api_error(500, "could not stage the upload: " + error)
  }
}

///|
/// Map an `upload_finish` error: a hash or size mismatch is a 400, an expired upload 409,
/// a byte limit 413, a missing upload 404, anything else 500.
fn map_upload_finish_error(error : String) -> ApiError {
  if error.contains("sha256") || error.contains("incomplete") {
    api_error(400, error)
  } else if error.contains("expired") || @launcher.is_conflict_error(error) {
    api_error(409, error)
  } else if @launcher.is_too_large_error(error) {
    api_error(413, error)
  } else if @launcher.is_not_found_error(error) {
    api_error(404, error)
  } else {
    api_error(500, "could not finish the upload: " + error)
  }
}

///|
/// A JSON number for an `Int64` counter (byte sizes, Unix seconds), keeping exact digits.
fn json_int64(value : Int64) -> @json.Json {
  Json::number(value.to_double(), repr=value.to_string())
}

///|
/// Parse a JSON non-negative integer (`size`): only integer literals count, never a
/// fraction or exponent, and the value must fit an `Int64`.
fn json_nonneg_i64(value : @json.Json) -> Int64? {
  match value {
    @json.Json::Number(number, repr~) =>
      match repr {
        Some(raw) =>
          if raw.contains(".") ||
            raw.contains("e") ||
            raw.contains("E") ||
            raw.has_prefix("-") {
            None
          } else {
            match parse_u64(raw) {
              Some(parsed) if parsed <= 9223372036854775807UL =>
                Some(parsed.reinterpret_as_int64())
              _ => None
            }
          }
        None =>
          if number.is_finite() &&
            number >= 0.0 &&
            number == number.floor() &&
            number <= 9007199254740992.0 {
            Some(number.to_int64())
          } else {
            None
          }
      }
    _ => None
  }
}

///|
/// Whether a string is exactly 64 lowercase hexadecimal characters.
fn is_sha256_hex(value : String) -> Bool {
  let bytes = @utf8.encode(value)
  if bytes.length() != 64 {
    return false
  }
  for byte in bytes {
    let b = byte.to_int()
    let ok = (b >= 48 && b <= 57) || (b >= 97 && b <= 102)
    if !ok {
      return false
    }
  }
  true
}

///|
/// Find a source by id in the launcher's list.
fn find_source(
  sources : Array[@launcher.Source],
  source_id : String,
) -> @launcher.Source? {
  for source in sources {
    if source.id == source_id {
      return Some(source)
    }
  }
  None
}

///|
/// The wire view of one source: exactly the launcher's `Source` JSON shape (no bytes),
/// including the Unix-seconds `created_at` the store records.
fn source_json(source : @launcher.Source) -> @json.Json {
  source.to_json()
}

///|
/// The wire view of one artifact: the launcher's `Artifact` JSON shape (workspace-relative
/// `path`; `from` outputs|pinned|declared; Unix-seconds `created_at`).
fn artifact_json(artifact : @launcher.Artifact) -> @json.Json {
  artifact.to_json()
}

///|
/// The `201` body of a begun upload (the launcher's `UploadTicket` shape).
fn upload_ticket_json(ticket : @launcher.UploadTicket) -> @json.Json {
  ticket.to_json()
}

///|
/// One staged upload after completion (also the `PUT .../content` success body).
fn upload_info_json(info : @launcher.UploadInfo) -> @json.Json {
  info.to_json()
}

///|
/// A session-scoped file request must name a session the console can see: any session
/// directory or launch record passes, matching `GET /api/sessions/{id}` visibility.
async fn require_session_file_scope(
  state : ServerState,
  id : String,
) -> Result[Unit, ApiError] {
  match resolve_session(state, id) {
    Ok(_) => Ok(())
    Err(error) => Err(error)
  }
}

///|
/// Best-effort removal of a staging upload after a failed streaming upload. The original
/// error is what the caller reports; a cleanup failure is only a warning.
async fn best_effort_delete_upload(home : String, upload_id : String) -> Unit {
  match @launcher.upload_delete(home, upload_id) {
    Ok(_) => ()
    Err(error) =>
      eprintln(
        "limes-console: warning: could not remove the staging upload " +
        rust_quote(upload_id) +
        ": " +
        error,
      )
  }
}

///|
/// Whether the local host bridge was configured by the host entry. Both variables must be
/// present: the config parser refuses a partial pair, and a manually built Config with only
/// one half stays disabled rather than reporting an unusable bridge.
fn host_bridge_available(config : @core.Config) -> Bool {
  config.host_bridge_url.length() > 0 && config.host_bridge_token.length() > 0
}

///|
/// `GET /api/host` — what this console can do for the browser's file controls. `files`
/// is true only when the launcher shares the state root with sessions; `host_bridge` is
/// `null` unless the local host entry configured both bridge variables, in which case it is
/// the loopback origin and bearer token the browser calls directly (ADR 0034). The bridge is
/// local-only: K8s, remote and read-only consoles keep `null`.
async fn handle_host(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Result[Unit, ApiError] {
  let host_bridge = if host_bridge_available(state.config) {
    Json::object({
      "url": Json::string(state.config.host_bridge_url),
      "token": Json::string(state.config.host_bridge_token),
    })
  } else {
    Json::null()
  }
  send_json_value(
    req,
    res,
    200,
    Json::object({
      "files": json_bool(files_available(state.config)),
      "host_bridge": host_bridge,
    }),
  )
  Ok(())
}

///|
/// `POST /api/uploads` — begin staging one file: `{name, size, sha256?}`. Validates the
/// relative name, size bound and hash shape before any byte moves and returns the ticket
/// the client streams to.
async fn handle_upload_begin(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Result[Unit, ApiError] {
  if !files_available(state.config) {
    return Err(api_error(400, files_unavailable_message(state.config)))
  }
  let prefix = "body must be a JSON object with a \"name\" string and a \"size\" integer"
  let raw = match read_json_body(req, prefix) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let fields = match raw {
    @json.Json::Object(fields) => fields
    _ =>
      return Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: expected a JSON object",
        ),
      )
  }
  let name = match fields.get("name") {
    Some(@json.Json::String(value)) => value
    Some(_) =>
      return Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: name: invalid type, expected a string",
        ),
      )
    None =>
      return Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: missing field `name`",
        ),
      )
  }
  let size = match fields.get("size") {
    Some(@json.Json::Number(_, ..)) =>
      match json_nonneg_i64(fields.get("size").unwrap()) {
        Some(value) => value
        None =>
          return Err(
            api_reject(
              prefix, "size must be a non-negative integer number of bytes",
            ),
          )
      }
    Some(_) =>
      return Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: size: invalid type, expected an integer",
        ),
      )
    None =>
      return Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: missing field `size`",
        ),
      )
  }
  let sha256 : String? = match fields.get("sha256") {
    None | Some(@json.Json::Null) => None
    Some(@json.Json::String(value)) => {
      if !is_sha256_hex(value) {
        return Err(
          api_reject(
            prefix, "sha256 must be 64 lowercase hexadecimal characters",
          ),
        )
      }
      Some(value)
    }
    Some(_) =>
      return Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: sha256: invalid type, expected a string",
        ),
      )
  }
  let limits = match file_limits() {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let normalized = match @launcher.normalize_relative_path(name) {
    Ok(value) => value
    Err(error) => return Err(api_error(400, error))
  }
  if size > limits.max_upload_bytes {
    return Err(
      api_error(
        413,
        "file is " +
        size.to_string() +
        " bytes; the upload limit is " +
        limits.max_upload_bytes.to_string() +
        " bytes (LIMES_MAX_UPLOAD_BYTES)",
      ),
    )
  }
  let home = state.config.home
  let ticket = match
    @launcher.upload_begin(home, normalized, size, sha256, limits) {
    Ok(ticket) => ticket
    Err(error) => return Err(map_upload_begin_error(error))
  }
  send_json_value(req, res, 201, upload_ticket_json(ticket))
  Ok(())
}

///|
/// `PUT /api/uploads/{id}/content` — stream the raw bytes (`application/octet-stream` or
/// no Content-Type) into the staging blob. Content-Length is checked before reading when
/// present; the stream is bounded by the begin-declared size and append errors are mapped.
/// Any failure after bytes start removes the staging directory (best effort).
async fn handle_upload_content(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  id : String,
) -> Result[Unit, ApiError] {
  match check_upload_id(id) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let home = state.config.home
  let limits = match file_limits() {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let info = match @launcher.upload_get(home, id) {
    Ok(Some(info)) => info
    Ok(None) =>
      return Err(api_error(404, "no upload with id " + rust_quote(id)))
    Err(error) =>
      return Err(api_error(500, "could not read the upload: " + error))
  }
  if info.state == "complete" {
    return Err(
      api_error(
        409,
        "upload " +
        rust_quote(id) +
        " is already complete; start a new upload to send the file again",
      ),
    )
  }
  if info.expires_at <= @launcher.now_seconds() {
    return Err(
      api_error(
        409,
        "upload " + rust_quote(id) + " has expired; start a new upload",
      ),
    )
  }
  // Content-Type is optional; when present it must be application/octet-stream (parameters
  // are ignored, case-insensitive). JSON and multipart are refused before reading.
  match req.headers.get("Content-Type") {
    Some(raw) => {
      let value = raw.to_owned()
      let media_raw = match value.find(";") {
        Some(index) => value[:index].to_owned()
        None => value
      }
      let media = ascii_lower(media_raw.trim().to_owned())
      if media != "application/octet-stream" && media != "" {
        return Err(
          api_error(
            415,
            "upload content must be sent as application/octet-stream, got " +
            rust_quote(media),
          ),
        )
      }
    }
    None => ()
  }
  // An honest Content-Length above the declared size is refused before a byte is read.
  match req.headers.get("Content-Length") {
    Some(raw) => {
      let raw_text = raw.to_owned().trim().to_owned()
      match parse_u64(raw_text) {
        Some(declared) =>
          if declared > info.size.reinterpret_as_uint64() ||
            declared > limits.max_upload_bytes.reinterpret_as_uint64() {
            best_effort_delete_upload(home, id)
            return Err(
              api_error(
                413,
                "upload is " +
                info.size.to_string() +
                " bytes; the request body declares " +
                raw_text +
                " bytes",
              ),
            )
          }
        None => ()
      }
    }
    None => ()
  }
  let reader = req.body.reader(no_buffer=true) catch {
    _ => {
      best_effort_delete_upload(home, id)
      return Err(api_error(400, "could not read the request body"))
    }
  }
  let mut received : Int64 = 0
  while true {
    let chunk : Bytes? = reader.read() catch {
      _ => {
        best_effort_delete_upload(home, id)
        return Err(api_error(400, "could not read the request body"))
      }
    }
    match chunk {
      None => break
      Some(bytes) => {
        if bytes.length() == 0 {
          continue
        }
        received += bytes.length().to_int64()
        if received > info.size {
          best_effort_delete_upload(home, id)
          return Err(
            api_error(
              413,
              "upload is " +
              info.size.to_string() +
              " bytes; the request body exceeded it",
            ),
          )
        }
        match @launcher.upload_append(home, id, bytes, limits) {
          Ok(_) => ()
          Err(error) => {
            best_effort_delete_upload(home, id)
            return Err(map_upload_append_error(error))
          }
        }
      }
    }
  }
  if received != info.size {
    best_effort_delete_upload(home, id)
    return Err(
      api_error(
        400,
        "upload is " +
        info.size.to_string() +
        " bytes, but " +
        received.to_string() +
        " were received; start a new upload",
      ),
    )
  }
  let finished = match @launcher.upload_finish(home, id, limits) {
    Ok(info) => info
    Err(error) => {
      best_effort_delete_upload(home, id)
      return Err(map_upload_finish_error(error))
    }
  }
  send_json_value(req, res, 200, upload_info_json(finished))
  Ok(())
}

///|
/// `DELETE /api/uploads/{id}` — drop a staged upload. Idempotent: a missing upload is
/// still a 204, so a retrying client cannot wedge.
async fn handle_upload_delete(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  id : String,
) -> Result[Unit, ApiError] {
  match check_upload_id(id) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  match @launcher.upload_delete(state.config.home, id) {
    Ok(_) => ()
    Err(error) =>
      return Err(
        api_error(500, "could not remove the staging upload: " + error),
      )
  }
  send_no_content(req, res)
  Ok(())
}

///|
/// `GET /api/sessions/{id}/sources` — the attached sources from the `sources` table
/// (via `console/launcher`) (no bytes).
async fn handle_sources_list(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  id : String,
) -> Result[Unit, ApiError] {
  match require_session_file_scope(state, id) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let sources = match @launcher.session_sources(state.config.home, id) {
    Ok(value) => value
    Err(error) =>
      return Err(api_error(500, "could not read the session sources: " + error))
  }
  let items : Array[@json.Json] = []
  for source in sources {
    items.push(source_json(source))
  }
  send_json_value(
    req,
    res,
    200,
    Json::object({ "session": Json::string(id), "sources": Json::array(items) }),
  )
  Ok(())
}

///|
/// `GET /api/sessions/{id}/sources/{sid}/content` — download one source's original bytes
/// from the seed. Source downloads are not audited (only artifact downloads are; source
/// bytes never left the seed before this route).
async fn handle_source_content(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  id : String,
  sid : String,
) -> Result[Unit, ApiError] {
  match require_session_file_scope(state, id) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  match check_source_id(sid) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let home = state.config.home
  let sources = match @launcher.session_sources(home, id) {
    Ok(value) => value
    Err(error) =>
      return Err(api_error(500, "could not read the session sources: " + error))
  }
  let source = match find_source(sources, sid) {
    Some(value) => value
    None =>
      return Err(
        api_error(
          404,
          "no source with id " +
          rust_quote(sid) +
          " in session " +
          rust_quote(id),
        ),
      )
  }
  if source.kind == "git" {
    return Err(
      api_error(
        400,
        "source " +
        rust_quote(sid) +
        " is a git repository, not a downloadable file",
      ),
    )
  }
  let filename = basename_of(source.original_name)
  if req.meth is Head {
    // HEAD answers from metadata but still proves the seed file exists, so a missing
    // file is the same 404 as GET.
    match @launcher.source_path(home, id, sid) {
      Ok(Some(_)) => ()
      Ok(None) =>
        return Err(
          api_error(
            404,
            "the source " +
            rust_quote(sid) +
            " is not on disk in session " +
            rust_quote(id),
          ),
        )
      Err(error) =>
        return Err(api_error(500, "could not read the source: " + error))
    }
    send_head_value(
      req,
      res,
      200,
      "application/octet-stream",
      source.bytes,
      "attachment",
      filename,
    )
    return Ok(())
  }
  let file = match @launcher.read_source_file(home, id, sid) {
    Ok(value) => value
    Err(error) =>
      if @launcher.is_not_found_error(error) {
        return Err(
          api_error(
            404,
            "the source " + rust_quote(sid) + " is not on disk: " + error,
          ),
        )
      } else if @launcher.is_invalid_path_error(error) {
        return Err(api_error(400, error))
      } else {
        return Err(api_error(500, "could not read the source: " + error))
      }
  }
  send_bytes_value(
    req,
    res,
    200,
    file.bytes,
    "application/octet-stream",
    "attachment",
    filename,
  )
  Ok(())
}

///|
/// `GET /api/sessions/{id}/workspace` — the bounded tree of the working copy (or the seed
/// before the copy exists), with running/diff flags, skipped heavy dirs and truncation.
async fn handle_workspace_tree(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  id : String,
) -> Result[Unit, ApiError] {
  match require_session_file_scope(state, id) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let limits = match file_limits() {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let tree = match @launcher.workspace_tree(state.config.home, id, limits) {
    Ok(value) => value
    Err(error) => return Err(map_workspace_error(error))
  }
  let entries : Array[@json.Json] = []
  for entry in tree.entries {
    entries.push(
      Json::object({
        "path": Json::string(entry.path),
        "kind": Json::string(entry.kind),
        "bytes": json_int64(entry.bytes),
        "mtime": json_int64(entry.mtime),
      }),
    )
  }
  send_json_value(
    req,
    res,
    200,
    Json::object({
      "session": Json::string(id),
      "root": Json::string(tree.root),
      "running": json_bool(tree.running),
      "diff": json_bool(tree.diff),
      "entries": Json::array(entries),
      "skipped": json_string_array(tree.skipped),
      "truncated": json_bool(tree.truncated),
    }),
  )
  Ok(())
}

///|
/// Parse the `path` and `download` query parameters of a workspace file request. MoonBack
/// has already percent-decoded the query once (`%2F` → `/`, `%20`/`+` → space); the path
/// is still validated by the launcher's normalizer before any filesystem call.
fn parse_workspace_file_query(
  req : @moonback.Request,
) -> Result[(String, Bool), ApiError] {
  let mut raw_path : String? = None
  let mut raw_download : String? = None
  for pair in req.query().iter() {
    let (name, value) = pair
    if name == "path" {
      raw_path = Some(value)
    }
    if name == "download" {
      raw_download = Some(value)
    }
  }
  let path = match raw_path {
    Some(value) if value.length() > 0 => value
    _ =>
      return Err(
        api_error(
          400, "workspace file path is required: use ?path=<relative path>",
        ),
      )
  }
  let download = match raw_download {
    None => false
    Some(value) =>
      if value == "1" || value == "true" {
        true
      } else if value == "0" || value == "false" || value == "" {
        false
      } else {
        return Err(
          api_error(
            400,
            "download must be 1 or true (or 0/false), got " + rust_quote(value),
          ),
        )
      }
  }
  Ok((path, download))
}

///|
/// `GET/HEAD /api/sessions/{id}/workspace/file?path=…[&download=1]` — safe preview (text
/// or raster image, inline) or an attachment download. HEAD answers from metadata and
/// never reads the bytes.
async fn handle_workspace_file(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  id : String,
) -> Result[Unit, ApiError] {
  match require_session_file_scope(state, id) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let (raw_path, download) = match parse_workspace_file_query(req) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let path = match @launcher.normalize_relative_path(raw_path) {
    Ok(value) => value
    Err(error) => return Err(api_error(400, error))
  }
  let home = state.config.home
  let limits = match file_limits() {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if req.meth is Head {
    let stat = match @launcher.workspace_file_stat(home, id, path) {
      Ok(value) => value
      Err(error) => return Err(map_workspace_error(error))
    }
    if download {
      send_head_value(
        req,
        res,
        200,
        "application/octet-stream",
        stat.size,
        "attachment",
        stat.filename,
      )
      return Ok(())
    }
    let content_type = match stat.content_type_for_preview {
      Some(value) => value
      None => return Err(api_error(415, PREVIEW_UNSUPPORTED))
    }
    if stat.size > limits.max_preview_bytes {
      return Err(api_error(413, PREVIEW_TOO_LARGE))
    }
    send_head_value(
      req,
      res,
      200,
      content_type,
      stat.size,
      "inline",
      stat.filename,
    )
    return Ok(())
  }
  let file = match
    @launcher.read_workspace_file(home, id, path, limits, download) {
    Ok(value) => value
    Err(error) =>
      if download {
        return Err(map_workspace_error(error))
      } else {
        return Err(map_preview_error(error))
      }
  }
  if download {
    send_bytes_value(
      req,
      res,
      200,
      file.bytes,
      "application/octet-stream",
      "attachment",
      file.filename,
    )
  } else {
    send_bytes_value(
      req,
      res,
      200,
      file.bytes,
      file.content_type,
      "inline",
      file.filename,
    )
  }
  Ok(())
}

///|
/// `GET /api/sessions/{id}/diff` — the host-written `workspace.diff` as plain text; a 404
/// JSON error before the host has written it.
async fn handle_diff(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  id : String,
) -> Result[Unit, ApiError] {
  match require_session_file_scope(state, id) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let diff = match @launcher.read_diff(state.config.home, id) {
    Ok(value) => value
    Err(error) =>
      if error.contains("too large") {
        return Err(api_error(413, error))
      } else {
        return Err(
          api_error(500, "could not read the workspace diff: " + error),
        )
      }
  }
  match diff {
    Some(text) => {
      send_text_value(req, res, 200, text)
      Ok(())
    }
    None =>
      Err(
        api_error(
          404,
          "no diff has been written for session " + rust_quote(id) + " yet",
        ),
      )
  }
}

///|
/// Lazy snapshot of a stopped session's `outputs/` before listing deliverables. A running
/// session's outputs are not frozen yet, so the list shows the recorded artifacts as they
/// are. A session with no directory yet (a launch-only record) has nothing to snapshot;
/// an I/O failure or an artifact count limit is reported as a 500/409.
async fn snapshot_if_stopped(
  state : ServerState,
  id : String,
) -> Result[Unit, ApiError] {
  let home = state.config.home
  let running = @launcher.session_running(home, id)
  if running {
    return Ok(())
  }
  let limits = match file_limits() {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  match @launcher.snapshot_outputs(home, id, limits) {
    Ok(_) => Ok(())
    Err(error) =>
      if @launcher.is_not_found_error(error) {
        Ok(())
      } else if @launcher.is_conflict_error(error) {
        Err(api_error(409, error))
      } else if @launcher.is_too_large_error(error) {
        Err(api_error(413, error))
      } else {
        Err(api_error(500, "could not snapshot the session outputs: " + error))
      }
  }
}

///|
/// `GET /api/sessions/{id}/artifacts` — deliverables (`outputs/` + pinned files), with a
/// lazy snapshot when the session is no longer running.
async fn handle_artifacts_list(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  id : String,
) -> Result[Unit, ApiError] {
  match require_session_file_scope(state, id) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  match snapshot_if_stopped(state, id) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let artifacts = match @launcher.list_artifacts(state.config.home, id) {
    Ok(value) => value
    Err(error) =>
      return Err(
        api_error(500, "could not read the session artifacts: " + error),
      )
  }
  let items : Array[@json.Json] = []
  for artifact in artifacts {
    items.push(artifact_json(artifact))
  }
  send_json_value(
    req,
    res,
    200,
    Json::object({
      "session": Json::string(id),
      "artifacts": Json::array(items),
    }),
  )
  Ok(())
}

///|
/// `POST /api/sessions/{id}/artifacts` — pin one workspace file into the immutable
/// artifact store: `{path, title?}`. 201 when a new snapshot was created, 200 when the
/// same path+hash was already pinned. The action is audited as `artifact_pin`.
async fn handle_artifact_pin(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  identity : @core.Identity,
  id : String,
) -> Result[Unit, ApiError] {
  match require_session_file_scope(state, id) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let prefix = "body must be a JSON object with a \"path\" string and optional \"title\" string"
  let raw = match read_json_body(req, prefix) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let fields = match raw {
    @json.Json::Object(fields) => fields
    _ =>
      return Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: expected a JSON object",
        ),
      )
  }
  let raw_path = match fields.get("path") {
    Some(@json.Json::String(value)) => value
    Some(_) =>
      return Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: path: invalid type, expected a string",
        ),
      )
    None =>
      return Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: missing field `path`",
        ),
      )
  }
  let title : String? = match fields.get("title") {
    None | Some(@json.Json::Null) => None
    Some(@json.Json::String(value)) => Some(value)
    Some(_) =>
      return Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: title: invalid type, expected a string",
        ),
      )
  }
  let raw_path = raw_path.trim().to_owned()
  if raw_path.length() == 0 {
    return Err(
      api_error(
        400, "artifact path is required: give a workspace-relative file path",
      ),
    )
  }
  let path = match @launcher.normalize_relative_path(raw_path) {
    Ok(value) => value
    Err(error) => return Err(api_error(400, error))
  }
  let home = state.config.home
  let limits = match file_limits() {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let outcome = @launcher.pin_artifact(home, id, path, title, limits)
  match outcome {
    Ok((artifact, created)) => {
      @core.record(home, identity.user, @core.ACTION_ARTIFACT_PIN, id, true)
      let status = if created { 201 } else { 200 }
      send_json_value(
        req,
        res,
        status,
        Json::object({
          "artifact": artifact_json(artifact),
          "created": json_bool(created),
        }),
      )
      Ok(())
    }
    Err(error) => {
      @core.record(home, identity.user, @core.ACTION_ARTIFACT_PIN, id, false)
      Err(map_pin_error(error))
    }
  }
}

///|
/// Map a `pin_artifact` error using the launcher's stable prefixes: missing file 404,
/// byte limits 413, count conflicts 409, an unusable path or symlink 400, else 500.
fn map_pin_error(error : String) -> ApiError {
  if @launcher.is_not_found_error(error) {
    api_error(404, error)
  } else if @launcher.is_too_large_error(error) {
    api_error(413, error)
  } else if @launcher.is_conflict_error(error) {
    api_error(409, error)
  } else if @launcher.is_invalid_path_error(error) {
    api_error(400, error)
  } else {
    api_error(500, "could not pin the file: " + error)
  }
}

///|
/// `GET/HEAD /api/sessions/{id}/artifacts/{aid}` — download one artifact snapshot with
/// `Content-Disposition: attachment`. Every attempt for a valid session + artifact id is
/// audited as `artifact_download` (ok true on success, false on refusal/failure); HEAD is
/// metadata only and writes no audit row.
async fn handle_artifact_download(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  identity : @core.Identity,
  id : String,
  aid : String,
) -> Result[Unit, ApiError] {
  match require_session_file_scope(state, id) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  match check_artifact_id(aid) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let home = state.config.home
  let audit = fn(ok : Bool) -> Unit {
    @core.record(home, identity.user, @core.ACTION_ARTIFACT_DOWNLOAD, id, ok)
  }
  let artifact = match @launcher.artifact_info(home, id, aid) {
    Ok(Some(value)) => value
    Ok(None) => {
      audit(false)
      return Err(
        api_error(
          404,
          "no artifact with id " +
          rust_quote(aid) +
          " in session " +
          rust_quote(id),
        ),
      )
    }
    Err(error) => {
      audit(false)
      return Err(
        api_error(500, "could not read the session artifacts: " + error),
      )
    }
  }
  let filename = basename_of(artifact.path)
  if req.meth is Head {
    // HEAD answers from metadata but still proves the snapshot file exists (same 404 as
    // GET when it is missing); a HEAD is not a download, so it writes no audit row.
    match @launcher.artifact_path(home, id, aid) {
      Ok(Some(_)) => ()
      Ok(None) =>
        return Err(
          api_error(
            404,
            "the artifact " +
            rust_quote(aid) +
            " is not on disk in session " +
            rust_quote(id),
          ),
        )
      Err(error) =>
        return Err(api_error(500, "could not read the artifact: " + error))
    }
    send_head_value(
      req,
      res,
      200,
      "application/octet-stream",
      artifact.bytes,
      "attachment",
      filename,
    )
    return Ok(())
  }
  match @launcher.artifact_bytes(home, id, aid) {
    Ok(bytes) => {
      audit(true)
      send_bytes_value(
        req, res, 200, bytes, "application/octet-stream", "attachment", filename,
      )
      Ok(())
    }
    Err(error) => {
      audit(false)
      if @launcher.is_not_found_error(error) {
        Err(
          api_error(
            404,
            "the artifact " + rust_quote(aid) + " is not on disk: " + error,
          ),
        )
      } else if @launcher.is_too_large_error(error) {
        Err(api_error(413, error))
      } else if @launcher.is_invalid_path_error(error) {
        Err(api_error(400, error))
      } else {
        Err(api_error(500, "could not read the artifact: " + error))
      }
    }
  }
}

///|
/// `GET /api/sessions/{id}/artifacts/{aid}/preview` — the safe preview policy applied to
/// an artifact's snapshot (text as `text/plain`, raster images by magic); everything else
/// is download-only (415) and an oversized preview is 413.
async fn handle_artifact_preview(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  id : String,
  aid : String,
) -> Result[Unit, ApiError] {
  match require_session_file_scope(state, id) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  match check_artifact_id(aid) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let home = state.config.home
  let limits = match file_limits() {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let file = match @launcher.artifact_preview(home, id, aid, limits) {
    Ok(value) => value
    Err(error) => return Err(map_preview_error(error))
  }
  send_bytes_value(
    req,
    res,
    200,
    file.bytes,
    file.content_type,
    "inline",
    file.filename,
  )
  Ok(())
}

///|
/// `POST /api/sessions/{id}/human-files` — attach one completed staging upload to a
/// running session's human channel: `{upload_id}`. The file lands under
/// `<home>/human/<session>/files/<name>` and the agent reads it at `/human/files/<name>`.
/// 201 with `{"file": {...}}` on success. The attempt is audited as `human_file` (ok true
/// on success, false on a failed attach); malformed bodies, a disabled files capability,
/// an unknown session and an unreachable K8s human channel are refused before the attempt
/// and are not audited.
async fn handle_human_files_attach(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  identity : @core.Identity,
  id : String,
) -> Result[Unit, ApiError] {
  let prefix = "body must be a JSON object with an \"upload_id\" string"
  let raw = match read_json_body(req, prefix) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let fields = match raw {
    @json.Json::Object(fields) => fields
    _ =>
      return Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: expected a JSON object",
        ),
      )
  }
  let upload_id = match fields.get("upload_id") {
    Some(@json.Json::String(value)) => value
    Some(_) =>
      return Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: upload_id: invalid type, expected a string",
        ),
      )
    None =>
      return Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: missing field `upload_id`",
        ),
      )
  }
  if !files_available(state.config) {
    return Err(api_error(400, files_unavailable_message(state.config)))
  }
  match require_session_file_scope(state, id) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  // On Kubernetes the human channel is shared only through the launch record's
  // human_claim; the same 501 as POST /messages refuses an unreachable channel.
  let records = launch_records(state)
  match records.get(id) {
    Some(record) =>
      if record.backend == "k8s" {
        match check_k8s_human_channel(state, id, record) {
          Err(error) => return Err(error)
          Ok(_) => ()
        }
      }
    None => ()
  }
  let limits = match file_limits() {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let home = state.config.home
  let outcome = @launcher.attach_human_file(home, id, upload_id, limits)
  match outcome {
    Ok(file) => {
      @core.record(home, identity.user, @core.ACTION_HUMAN_FILE, id, true)
      send_json_value(req, res, 201, Json::object({ "file": file.to_json() }))
      Ok(())
    }
    Err(error) => {
      @core.record(home, identity.user, @core.ACTION_HUMAN_FILE, id, false)
      Err(map_human_file_attach_error(error))
    }
  }
}

///|
/// Map an `attach_human_file` error using the launcher's stable prefixes: not-running,
/// duplicate/count conflicts are 409; byte limits are 413; unknown/expired/pending
/// uploads and bad paths are 400; anything else is 500.
fn map_human_file_attach_error(error : String) -> ApiError {
  if @launcher.is_human_file_not_running(error) ||
    @launcher.is_conflict_error(error) {
    api_error(409, error)
  } else if @launcher.is_too_large_error(error) {
    api_error(413, error)
  } else if @launcher.is_not_found_error(error) ||
    @launcher.is_invalid_path_error(error) ||
    error.contains("expired") ||
    error.contains("not complete") {
    api_error(400, error)
  } else {
    api_error(500, "could not attach the human file: " + error)
  }
}

///|
/// `GET /api/sessions/{id}/human-files` — the session's attached human files with their
/// agent-visible paths (`/human/files/<name>`), in insertion order. Unaudited.
async fn handle_human_files_list(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  id : String,
) -> Result[Unit, ApiError] {
  match require_session_file_scope(state, id) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let files = match @launcher.list_human_files(state.config.home, id) {
    Ok(value) => value
    Err(error) =>
      return Err(
        api_error(500, "could not read the session's human files: " + error),
      )
  }
  let items : Array[@json.Json] = []
  for file in files {
    items.push(file.to_json())
  }
  send_json_value(
    req,
    res,
    200,
    Json::object({ "session": Json::string(id), "files": Json::array(items) }),
  )
  Ok(())
}

///|
/// `GET,HEAD /api/sessions/{id}/export/patch` — download the host-written
/// `workspace.diff` as `limes-<id>.patch` (`text/plain; charset=utf-8`, attachment,
/// nosniff). HEAD returns headers only; a missing diff is 404; unaudited.
async fn handle_export_patch(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  id : String,
) -> Result[Unit, ApiError] {
  match require_session_file_scope(state, id) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let diff = match @launcher.read_diff(state.config.home, id) {
    Ok(value) => value
    Err(error) =>
      if error.contains("too large") {
        return Err(api_error(413, error))
      } else {
        return Err(
          api_error(500, "could not read the workspace diff: " + error),
        )
      }
  }
  match diff {
    Some(text) => {
      let bytes = @utf8.encode(text)
      let filename = "limes-" + id + ".patch"
      let headers : Map[String, String] = {
        "Content-Type": "text/plain; charset=utf-8",
        "Content-Length": bytes.length().to_string(),
        "X-Content-Type-Options": "nosniff",
        "Content-Disposition": attachment_disposition(filename),
      }
      if req.meth is Head {
        res.send_void(status=200, headers~)
      } else {
        let writer = res.respond(status=200, headers~)
        writer.write(bytes)
      }
      Ok(())
    }
    None =>
      Err(
        api_error(
          404,
          "no diff has been written for session " + rust_quote(id) + " yet",
        ),
      )
  }
}

///|
/// A quoted `Content-Disposition: attachment` header for a safe ASCII filename, falling
/// back to the RFC 5987 `filename*` form when the name contains a quote, backslash,
/// semicolon, control character or non-ASCII byte.
fn attachment_disposition(filename : String) -> String {
  let mut safe = filename.length() > 0
  for c in filename {
    let code = c.to_int()
    if code < 0x20 || code > 0x7e || c == '"' || c == '\\' || c == ';' {
      safe = false
    }
  }
  if safe {
    "attachment; filename=\"" + filename + "\""
  } else {
    content_disposition_header("attachment", filename)
  }
}

///|
/// Map a push error to the HTTP status the contract asks for: non-repo, running, gone
/// workdir, no changes and remote/auth failures are 409; a bad branch is 400; token/git
/// availability and internal failures are 500. The launcher has already redacted tokens
/// from every message.
fn map_push_error(error : String) -> ApiError {
  if @launcher.is_git_no_source(error) ||
    @launcher.is_git_push_running(error) ||
    @launcher.is_git_workdir_gone(error) ||
    @launcher.is_git_no_changes(error) ||
    @launcher.is_git_push_failure(error) {
    api_error(409, error)
  } else if @launcher.is_git_input_error(error) {
    api_error(400, error)
  } else {
    api_error(500, "could not push the branch: " + error)
  }
}

///|
/// `POST /api/sessions/{id}/push` — push a finished repository session's working copy to
/// its source remote as `HEAD:refs/heads/<branch>` (no force; default branch
/// `limes/<id>`). Body is a JSON object with an optional string `branch` (`{}` is the
/// default). The launcher commits uncommitted work-copy changes as `Limes
/// <agent@localhost>` with `limes: session <id>`; the seed, diff and human channel are
/// untouched. Success returns 200 `{session, branch, commit, pushed: true}`. The attempt
/// is audited as `git_push` (true on success, false after auth/scope for non-repo,
/// running, gone-workdir, no-changes and remote/commit failures); body/branch validation
/// and scope refusals happen before the attempt and are not audited.
async fn handle_push(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  identity : @core.Identity,
  id : String,
) -> Result[Unit, ApiError] {
  let prefix = "body must be a JSON object with an optional \"branch\" string"
  let raw = match read_json_body(req, prefix) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let fields = match raw {
    @json.Json::Object(fields) => fields
    _ =>
      return Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: expected a JSON object",
        ),
      )
  }
  let branch : String? = match fields.get("branch") {
    None | Some(@json.Json::Null) => None
    Some(@json.Json::String(value)) =>
      match @launcher.validate_branch(value) {
        Ok(normalized) => Some(normalized)
        Err(error) => return Err(api_error(400, error))
      }
    Some(_) =>
      return Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: branch: invalid type, expected a string",
        ),
      )
  }
  match require_session_file_scope(state, id) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let home = state.config.home
  let sources = match @launcher.session_sources(home, id) {
    Ok(value) => value
    Err(error) => {
      @core.record(home, identity.user, @core.ACTION_GIT_PUSH, id, false)
      return Err(api_error(500, "could not read the session sources: " + error))
    }
  }
  let mut has_git = false
  for source in sources {
    if source.kind == "git" {
      has_git = true
    }
  }
  if !has_git {
    @core.record(home, identity.user, @core.ACTION_GIT_PUSH, id, false)
    return Err(
      api_error(
        409,
        "session " + rust_quote(id) + " has no git repository source",
      ),
    )
  }
  if @launcher.session_running(home, id) {
    @core.record(home, identity.user, @core.ACTION_GIT_PUSH, id, false)
    return Err(
      api_error(
        409,
        "session " +
        rust_quote(id) +
        " is still running: stop it before pushing",
      ),
    )
  }
  let work = @core.join_path(
    @core.join_path(@core.join_path(home, "ephemeral"), id),
    "work",
  )
  if !path_is_directory(work) {
    @core.record(home, identity.user, @core.ACTION_GIT_PUSH, id, false)
    return Err(
      api_error(
        409,
        "the working copy for session " +
        rust_quote(id) +
        " is gone; nothing to push",
      ),
    )
  }
  match @launcher.push_session_branch(home, id, branch) {
    Ok(result) => {
      @core.record(home, identity.user, @core.ACTION_GIT_PUSH, id, true)
      send_json_value(
        req,
        res,
        200,
        Json::object({
          "session": Json::string(id),
          "branch": Json::string(result.branch),
          "commit": Json::string(result.commit),
          "pushed": Json::boolean(true),
        }),
      )
      Ok(())
    }
    Err(error) => {
      @core.record(home, identity.user, @core.ACTION_GIT_PUSH, id, false)
      Err(map_push_error(error))
    }
  }
}

///|
/// Dispatch one file-surface route after `dispatch` has authenticated the request and
/// decoded the path parameters. Every handler writes its own response (JSON, raw bytes,
/// text or 204) so streaming and HEAD work without buffering a reply object.
async fn handle_file_route(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  identity : @core.Identity,
  kind : RouteKind,
  id : String,
  sid : String,
  aid : String,
) -> Result[Unit, ApiError] {
  match kind {
    Host => handle_host(state, req, res)
    Uploads => handle_upload_begin(state, req, res)
    UploadContent => handle_upload_content(state, req, res, id)
    UploadDetail => handle_upload_delete(state, req, res, id)
    SessionSources => handle_sources_list(state, req, res, id)
    SessionSourceContent => handle_source_content(state, req, res, id, sid)
    SessionWorkspace => handle_workspace_tree(state, req, res, id)
    SessionWorkspaceFile => handle_workspace_file(state, req, res, id)
    SessionDiff => handle_diff(state, req, res, id)
    SessionArtifacts =>
      if req.meth is @http.Post {
        handle_artifact_pin(state, req, res, identity, id)
      } else {
        handle_artifacts_list(state, req, res, id)
      }
    SessionArtifactDetail =>
      handle_artifact_download(state, req, res, identity, id, aid)
    SessionArtifactPreview => handle_artifact_preview(state, req, res, id, aid)
    SessionHumanFiles =>
      if req.meth is @http.Post {
        handle_human_files_attach(state, req, res, identity, id)
      } else {
        handle_human_files_list(state, req, res, id)
      }
    SessionExportPatch => handle_export_patch(state, req, res, id)
    SessionPush => handle_push(state, req, res, identity, id)
    Projects =>
      if req.meth is @http.Post {
        handle_project_create(state, req, res, identity)
      } else {
        handle_projects_list(state, req, res)
      }
    ProjectDetail =>
      match req.meth {
        @http.Put => handle_project_update(state, req, res, identity, id)
        @http.Delete => handle_project_delete(state, req, res, identity, id)
        _ => handle_project_get(state, req, res, id)
      }
    _ => Ok(())
  }
}
