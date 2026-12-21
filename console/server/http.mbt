///|
/// HTTP plumbing for the console adapter: JSON/text/empty response helpers with explicit
/// Content-Length (and no body on HEAD, matching axum/hyper), plus the 64 KiB bounded
/// request-body reader and JSON body validation.

///|
/// The 64 KiB ceiling on a message's text and a session's task, in UTF-8 bytes. These are
/// field limits applied after the JSON body is parsed, exactly like the Rust handlers.
pub let max_body_bytes : Int32 = 64 * 1024

///|
/// The raw request-body bound while reading a JSON body. Axum's default body limit is 2 MiB;
/// the Rust console accepts the JSON envelope around an exactly-64 KiB text/task, so the
/// reader bound must be larger than the field limit.
const MAX_JSON_BODY_BYTES : Int32 = 2 * 1024 * 1024

///|
priv struct ApiError {
  status : Int32
  message : String
}

///|
priv struct ApiReply {
  status : Int32
  body : @json.Json
}

///|
fn reply(status : Int32, body : @json.Json) -> ApiReply {
  { status, body, }
}

///|
fn api_error(status : Int32, message : String) -> ApiError {
  { status, message, }
}

///|
fn error_json(message : String) -> @json.Json {
  Json::object({ "error": Json::string(message) })
}

///|
fn api_reject(prefix : String, reason : String) -> ApiError {
  api_error(400, prefix + " (" + reason + ")")
}

///|
/// Build the response headers Content-Type + Content-Length plus any extras. Extras are
/// lowercased by MoonBack when the response is written.
fn response_headers(
  content_type : String,
  content_length : Int32,
  extra : Map[String, String]?,
) -> Map[String, String] {
  let headers : Map[String, String] = {
    "Content-Type": content_type,
    "Content-Length": content_length.to_string(),
  }
  match extra {
    Some(more) =>
      for k, v in more {
        headers[k] = v
      }
    None => ()
  }
  headers
}

///|
async fn send_json_value(
  req : @moonback.Request,
  res : @moonback.Responder,
  status : Int32,
  body : @json.Json,
  extra? : Map[String, String],
) -> Unit {
  let bytes = @utf8.encode(body.stringify())
  let headers = response_headers("application/json", bytes.length(), extra)
  if req.meth is Head {
    res.send_void(status~, headers~)
  } else {
    let writer = res.respond(status~, headers~)
    writer.write(bytes)
  }
}

///|
async fn send_error_json(
  req : @moonback.Request,
  res : @moonback.Responder,
  status : Int32,
  message : String,
  extra? : Map[String, String],
) -> Unit {
  match extra {
    Some(headers) =>
      send_json_value(req, res, status, error_json(message), extra=headers)
    None => send_json_value(req, res, status, error_json(message))
  }
}

///|
async fn send_text_value(
  req : @moonback.Request,
  res : @moonback.Responder,
  status : Int32,
  text : String,
) -> Unit {
  let bytes = @utf8.encode(text)
  let headers = response_headers(
    "text/plain; charset=utf-8",
    bytes.length(),
    None,
  )
  if req.meth is Head {
    res.send_void(status~, headers~)
  } else {
    let writer = res.respond(status~, headers~)
    writer.write(bytes)
  }
}

///|
/// A response with no body (405, 404 fallbacks). Content-Length is 0.
async fn send_empty(
  req : @moonback.Request,
  res : @moonback.Responder,
  status : Int32,
  extra? : Map[String, String],
) -> Unit {
  let _ = req
  let headers : Map[String, String] = { "Content-Length": "0" }
  match extra {
    Some(more) =>
      for k, v in more {
        headers[k] = v
      }
    None => ()
  }
  res.send_void(status~, headers~)
}

///|
/// Percent-encode one path component for a `Content-Disposition` `filename*=UTF-8''…`
/// parameter (RFC 5987): every byte except the URL unreserved set is `%XX`-encoded.
fn percent_encode_component(value : String) -> String {
  let bytes = @utf8.encode(value)
  let out = StringBuilder()
  for byte in bytes {
    let b = byte.to_int()
    let unreserved = (b >= 65 && b <= 90) ||
      (b >= 97 && b <= 122) ||
      (b >= 48 && b <= 57) ||
      b == 45 ||
      b == 46 ||
      b == 95 ||
      b == 126
    if unreserved {
      out.write_char(b.unsafe_to_char())
    } else {
      out.write_string("%" + byte.to_hex())
    }
  }
  out.to_string()
}

///|
/// `attachment; filename*=UTF-8''<pct>` (or `inline`), never a raw filename that could
/// inject a header.
fn content_disposition_header(kind : String, filename : String) -> String {
  kind + "; filename*=UTF-8''" + percent_encode_component(filename)
}

///|
/// The last path segment, for a download filename.
fn basename_of(path : String) -> String {
  match path.rev_find("/") {
    Some(index) => path[index + 1:].to_owned()
    None => path
  }
}

///|
/// Serve raw bytes with explicit Content-Length and nosniff. `disposition` is
/// `"inline"` or `"attachment"`. HEAD gets the headers and no body.
async fn send_bytes_value(
  req : @moonback.Request,
  res : @moonback.Responder,
  status : Int32,
  bytes : Bytes,
  content_type : String,
  disposition : String,
  filename : String,
) -> Unit {
  let headers : Map[String, String] = {
    "Content-Type": content_type,
    "Content-Length": bytes.length().to_string(),
    "X-Content-Type-Options": "nosniff",
    "Content-Disposition": content_disposition_header(disposition, filename),
  }
  if req.meth is Head {
    res.send_void(status~, headers~)
  } else {
    let writer = res.respond(status~, headers~)
    writer.write(bytes)
  }
}

///|
/// Like `send_bytes_value` but for HEAD-only answers that must not read the file: the
/// headers (including the real Content-Length) with no body.
async fn send_head_value(
  req : @moonback.Request,
  res : @moonback.Responder,
  status : Int32,
  content_type : String,
  content_length : Int64,
  disposition : String,
  filename : String,
) -> Unit {
  let _ = req
  let headers : Map[String, String] = {
    "Content-Type": content_type,
    "Content-Length": content_length.to_string(),
    "X-Content-Type-Options": "nosniff",
    "Content-Disposition": content_disposition_header(disposition, filename),
  }
  res.send_void(status~, headers~)
}

///|
/// A 204 response: no body and no Content-Length (RFC 9110 forbids it on 204).
async fn send_no_content(
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Unit {
  let _ = req
  res.send_void(status=204)
}

///|
/// Serve raw file bytes with the headers assets.rs sets: content-type, nosniff, no-cache,
/// content-length. HEAD gets the headers and no body.
async fn send_file_bytes(
  req : @moonback.Request,
  res : @moonback.Responder,
  bytes : Bytes,
  content_type : String,
) -> Unit {
  let headers : Map[String, String] = {
    "Content-Type": content_type,
    "Content-Length": bytes.length().to_string(),
    "X-Content-Type-Options": "nosniff",
    "Cache-Control": "no-cache",
  }
  let writer = res.respond(status=200, headers~)
  if !(req.meth is Head) {
    writer.write(bytes)
  }
}

///|
priv enum BodyError {
  BodyTooLarge
  BodyReadFailed
}

///|
/// Read the request body as a stream through `RequestBody::reader`, stopping as soon as it
/// exceeds `limit`. MoonBack discards the unread remainder before the next request on the
/// connection, so an early 413 does not corrupt keep-alive.
async fn read_body_limited(
  req : @moonback.Request,
  limit : Int32,
) -> Result[Bytes, BodyError] {
  let reader = req.body.reader(no_buffer=true) catch {
    _ => return Err(BodyReadFailed)
  }
  let chunks : Array[Bytes] = []
  let mut total = 0
  while true {
    let chunk : Bytes? = reader.read() catch { _ => return Err(BodyReadFailed) }
    match chunk {
      None => break
      Some(bytes) => {
        total += bytes.length()
        if total > limit {
          return Err(BodyTooLarge)
        }
        chunks.push(bytes)
      }
    }
  }
  let out : Array[Byte] = []
  for chunk in chunks {
    out.push_iter(chunk.iter())
  }
  Ok(Bytes::from_array(out))
}

///|
/// Read and parse a JSON request body the way the Rust handlers see it: Content-Type checked
/// first (axum's Json extractor), then the 2 MiB raw body bound (axum's default), then JSON
/// syntax. The error prefix is the handler's own "body must be ..." sentence. The 64 KiB
/// limits on text and task are field limits applied after parsing, as in the Rust handlers.
async fn read_json_body(
  req : @moonback.Request,
  prefix : String,
) -> Result[@json.Json, ApiError] {
  let content_type_ok = match req.headers.get("Content-Type") {
    Some(value) => json_mime_ok(value.to_owned())
    None => false
  }
  if !content_type_ok {
    return Err(
      api_reject(
        prefix, "Expected request with `Content-Type: application/json`",
      ),
    )
  }
  let raw = match read_body_limited(req, MAX_JSON_BODY_BYTES) {
    Ok(raw) => raw
    Err(BodyTooLarge) =>
      return Err(
        api_reject(
          prefix, "Failed to buffer the request body: length limit exceeded",
        ),
      )
    Err(BodyReadFailed) =>
      return Err(
        api_reject(
          prefix, "Failed to buffer the request body: could not read it",
        ),
      )
  }
  let text = @utf8.decode(raw) catch {
    _ =>
      return Err(
        api_reject(
          prefix, "Failed to parse the request body as JSON: body is not valid UTF-8",
        ),
      )
  }
  let parsed = @json.parse(text) catch {
    error =>
      return Err(
        api_reject(
          prefix,
          "Failed to parse the request body as JSON: " + error.to_string(),
        ),
      )
  }
  Ok(parsed)
}

///|
/// Render a handler error in the one JSON shape the UI understands.
async fn send_api_error(
  req : @moonback.Request,
  res : @moonback.Responder,
  error : ApiError,
) -> Unit {
  send_error_json(req, res, error.status, error.message)
}

///|
async fn send_reply(
  req : @moonback.Request,
  res : @moonback.Responder,
  reply_value : ApiReply,
) -> Unit {
  send_json_value(req, res, reply_value.status, reply_value.body)
}

///|
/// JSON numbers for counters and floats. `cost_usd` keeps a decimal point the way
/// serde_json writes an f64 (`0.0`, `0.25`); UInt64 counters keep their exact digits.
fn json_u64(value : UInt64) -> @json.Json {
  Json::number(value.to_double(), repr=value.to_string())
}

///|
fn json_int(value : Int32) -> @json.Json {
  Json::number(value.to_double(), repr=value.to_string())
}

///|
fn json_u32(value : UInt32) -> @json.Json {
  Json::number(value.to_double(), repr=value.to_string())
}

///|
fn json_cost(value : Double) -> @json.Json {
  let raw = value.to_string()
  let repr = if raw.contains(".") ||
    raw.contains("e") ||
    raw.contains("E") ||
    raw.contains("n") ||
    raw.contains("i") {
    raw
  } else {
    raw + ".0"
  }
  Json::number(value, repr~)
}

///|
fn json_bool(value : Bool) -> @json.Json {
  Json::boolean(value)
}

///|
/// `null` for a missing optional field, or the string.
fn json_opt_string(value : String?) -> @json.Json {
  match value {
    Some(text) => Json::string(text)
    None => Json::null()
  }
}
