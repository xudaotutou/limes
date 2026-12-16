// Session id validation for ids that arrive over HTTP.
//
// A session id comes from outside the program — it is a URL path segment — and it is joined
// onto $LIMES_HOME/sessions to find a directory. "..", an encoded separator or an absolute
// path would leave that root, so the id is checked before any filesystem call. The rules are
// the host's (host/src/sessions.rs, validate_id), restated here because the console cannot
// depend on the host crate; they are deliberately at least as strict as the writer's rules,
// so everything the host writes is reachable and nothing else is.
//
// Percent-decoding happens before this runs: a router decodes %2f into "/", so
// /api/sessions/..%2f..%2fetc/events really does reach with "../../etc" and is rejected here.
// The router's own segment matching is not trusted as validation.

///|
/// The longest id the host writes; a longer one is not a session.
pub const MAX_ID_LEN : Int32 = 128

///|
/// Why an id was refused, in words safe to return to a client.
pub(all) struct InvalidSessionId {
  message : String
}

///|
pub fn InvalidSessionId::message(self : InvalidSessionId) -> String {
  self.message
}

///|
pub impl Show for InvalidSessionId with fn to_string(self : InvalidSessionId) -> String {
  self.message
}

///|
pub extend InvalidSessionId with Show::{to_string}

///|
fn invalid_session_id(message : String) -> InvalidSessionId {
  { message, }
}

///|
/// Accept an id only when it is exactly one ordinary path component.
///
/// Refused: empty and blank ids, anything over MAX_ID_LEN bytes, either path separator,
/// ".." anywhere, a leading dot (hidden files and the legacy ".lock"), control characters,
/// and a NUL. Everything else — letters, digits, "-", "_" and anything else a filesystem
/// allows — is fine, because these ids were never validated beyond "one component" when
/// they were created.
pub fn validate_session_id(id : String) -> Result[Unit, InvalidSessionId] {
  if id.length() == 0 {
    return Err(invalid_session_id("a session id must not be empty"))
  }
  if is_blank(id) {
    return Err(invalid_session_id("a session id must not be blank"))
  }
  if utf8_len(id) > MAX_ID_LEN {
    return Err(
      invalid_session_id("a session id must be at most \{MAX_ID_LEN} bytes"),
    )
  }
  if id.contains("/") || id.contains("\\") {
    return Err(
      invalid_session_id(
        "a session id must not contain a path separator (after decoding)",
      ),
    )
  }
  if id.contains("..") {
    return Err(
      invalid_session_id(
        "a session id must not contain \"..\" (that would leave the sessions root)",
      ),
    )
  }
  if id.has_prefix(".") {
    return Err(
      invalid_session_id(
        "a session id must not start with a dot (that names a hidden file)",
      ),
    )
  }
  for char in id.iter() {
    if char.is_control() || char == '\u{0}' {
      return Err(
        invalid_session_id("a session id must not contain control characters"),
      )
    }
  }
  Ok(())
}
