///|
/// Static UI serving, matching crates/console/src/assets.rs:
///
/// 1. percent-decode the catch-all path; invalid UTF-8 is a plain 400 `Invalid URL: ...`;
/// 2. anything under `/api` is a JSON 404 (the catch-all is how unknown API paths arrive);
/// 3. a missing UI root answers `/` with a one-line note and every asset with a 404 note;
/// 4. only plain, non-hidden segments are accepted (400 with the Rust message);
/// 5. the candidate is canonicalized and must still be a regular file under the root;
/// 6. files get content-type, `x-content-type-options: nosniff` and `cache-control: no-cache`.

///|
async fn path_is_directory(path : String) -> Bool {
  try @fs.kind(path) catch {
    _ => false
  } noraise {
    kind => kind is Directory
  }
}

///|
async fn path_is_regular(path : String) -> Bool {
  try @fs.kind(path) catch {
    _ => false
  } noraise {
    kind => kind is Regular
  }
}

///|
fn join_under(base : String, relative : String) -> String {
  if base.has_suffix("/") || base.has_suffix("\\") {
    base + relative
  } else if base.contains("\\") && !base.has_suffix("/") {
    base + "\\" + relative
  } else {
    base + "/" + relative
  }
}

///|
/// Path-component containment (Rust `Path::starts_with`): equal, or under the root by a
/// separator. Both separators are checked so a Windows canonical path is still contained.
fn path_within(root : String, candidate : String) -> Bool {
  if candidate == root {
    return true
  }
  if root == "/" || root == "\\" {
    return candidate.has_prefix("/") || candidate.has_prefix("\\")
  }
  candidate.has_prefix(root + "/") || candidate.has_prefix(root + "\\")
}

///|
/// Resolve `relative` under `root`, following symlinks and refusing anything that escapes
/// or is not a regular file. Returns the canonical path.
async fn resolve_within(root : String, relative : String) -> String? {
  let canonical_root = @fs.realpath(root) catch { _ => return None }
  let joined = join_under(canonical_root, relative)
  let canonical_candidate = @fs.realpath(joined) catch { _ => return None }
  if !path_within(canonical_root, canonical_candidate) {
    return None
  }
  if !path_is_regular(canonical_candidate) {
    return None
  }
  Some(canonical_candidate)
}

///|
async fn static_not_found(
  req : @moonback.Request,
  res : @moonback.Responder,
  relative : String,
) -> Unit {
  send_text_value(req, res, 404, "not found: /" + relative + "\n")
}

///|
/// Serve one static request. `raw_tail` is the raw (percent-encoded) catch-all capture:
/// the request path with the single leading slash removed.
async fn serve_static(
  req : @moonback.Request,
  res : @moonback.Responder,
  ui_dist : String,
  raw_tail : String,
) -> Unit {
  let requested = match decode_path_param(raw_tail, "path") {
    Ok(value) => value
    Err(message) => {
      send_text_value(req, res, 400, message)
      return
    }
  }
  let trimmed = requested.trim_start(chars="/").to_owned()
  if trimmed == "api" || trimmed.has_prefix("api/") {
    send_error_json(req, res, 404, "no such endpoint")
    return
  }
  if !path_is_directory(ui_dist) {
    if requested.trim(chars="/").is_empty() {
      send_text_value(
        req,
        res,
        200,
        "limes console: no UI build at " +
        ui_dist +
        " — run `just ui` to build it; the JSON API is at /api/*.\n",
      )
    } else {
      send_text_value(
        req,
        res,
        404,
        "limes console: no UI build at " + ui_dist + "\n",
      )
    }
    return
  }
  let relative = match safe_relative_path(requested) {
    Ok(value) => value
    Err(message) => {
      send_text_value(req, res, 400, message + "\n")
      return
    }
  }
  match resolve_within(ui_dist, relative) {
    None => static_not_found(req, res, relative)
    Some(resolved) =>
      match
        (try @fs.read_binary(resolved) catch {
          _ => None
        } noraise {
          bytes => Some(bytes)
        }) {
        Some(bytes) =>
          send_file_bytes(req, res, bytes, static_content_type(resolved))
        None => static_not_found(req, res, relative)
      }
  }
}
