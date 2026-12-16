// Authentication: one shared bearer token for a single-operator console.
//
// The console is a control plane, so the default for **data** is deny: a request to
// /api/* is allowed only when it carries the bearer token configured in
// LIMES_CONSOLE_TOKEN. The token is compared in constant time, and every authenticated
// request has the same single operator identity (LIMES_CONSOLE_TOKEN_USER, "operator" by
// default). There are no other authentication modes and no administrator role.
//
// Two things are exempt, both because they carry no session data:
//
// - GET /api/health, a constant for a load balancer or curl;
// - everything that is not under /api — the page shell (the HTML and the built script),
//   which a browser must be able to fetch before it has any code to send a token with.
//
// The middleware covers paths that do not exist too, so an unauthenticated caller cannot
// tell 401 from 404 and enumerate the API.
//
// No other channel authenticates: not a query parameter, not a cookie. The page asks for the
// token once and keeps it in sessionStorage.

///|
/// The one API path that needs no token: a constant {"ok":true} for liveness checks.
pub const PUBLIC_PATH : String = "/api/health"

///|
/// The scheme, case-insensitively as HTTP requires.
const SCHEME : String = "Bearer"

///|
/// The maximum UTF-8 byte length of a user name: the single operator label and any user
/// name validated with validate_user_name.
pub const MAX_SUBJECT_BYTES : Int32 = 128

///|
/// Who the caller is, after authentication. Handlers read this from the request context;
/// they never look at the raw headers themselves.
pub(all) struct Identity {
  /// The single operator label every authenticated request carries.
  user : String
}

///|
pub fn Identity::new(user : String) -> Identity {
  { user, }
}

///|
pub impl Show for Identity with fn to_string(self : Identity) -> String {
  "Identity(user=\{debug_quote(self.user)})"
}

///|
pub extend Identity with Show::{to_string}

///|
/// A 401 with one JSON error shape the UI can show.
///
/// The server renders it as status 401, Content-Type application/json, body
/// {"error": message}, plus WWW-Authenticate: Bearer when challenge is true.
pub(all) struct Unauthorized {
  /// The error message; safe to return to a client.
  message : String
  /// Whether to add the WWW-Authenticate: Bearer challenge.
  challenge : Bool
}

///|
pub fn Unauthorized::bearer(message : String) -> Unauthorized {
  { message, challenge: true, }
}

///|
pub fn Unauthorized::plain(message : String) -> Unauthorized {
  { message, challenge: false, }
}

///|
pub impl Show for Unauthorized with fn to_string(self : Unauthorized) -> String {
  "Unauthorized(\{debug_quote(self.message)}, challenge=\{self.challenge})"
}

///|
pub extend Unauthorized with Show::{to_string}

///|
/// Whether a path is part of the page shell rather than the data API.
///
/// Everything outside /api is the shell: the HTML and the built script, identical for every
/// viewer. A browser has to be able to fetch those before it can hold a token.
pub fn is_shell(path : String) -> Bool {
  !path.has_prefix("/api/")
}

///|
/// Whether a request path bypasses authentication: the health probe or the page shell.
pub fn is_public_path(path : String) -> Bool {
  path == PUBLIC_PATH || is_shell(path)
}

///|
/// Compare two byte strings without returning early on the first mismatch.
///
/// Length is not hidden: a token's length is not the secret, its value is, and this code is
/// not on a path where an attacker can time length alone into a guess. The loop keeps the
/// per-byte work constant so a wrong-prefix guess cannot be distinguished.
pub fn constant_time_eq(a : Bytes, b : Bytes) -> Bool {
  if a.length() != b.length() {
    return false
  }
  let mut difference = 0
  for index in 0..<a.length() {
    difference = difference | (a[index].to_int() ^ b[index].to_int())
  }
  difference == 0
}

///|
/// Compare two strings in constant time over their UTF-8 bytes.
pub fn constant_time_eq_str(a : String, b : String) -> Bool {
  constant_time_eq(@utf8.encode(a), @utf8.encode(b))
}

///|
/// Split on Unicode whitespace the way Rust's str::split_whitespace does.
fn split_whitespace(value : String) -> Array[String] {
  let parts : Array[String] = []
  let current = StringBuilder()
  let mut has_chars = false
  for char in value.iter() {
    if char.is_whitespace() {
      if has_chars {
        parts.push(current.to_string())
        current.reset()
        has_chars = false
      }
    } else {
      current.write_char(char)
      has_chars = true
    }
  }
  if has_chars {
    parts.push(current.to_string())
  }
  parts
}

///|
/// Extract the bearer token from an Authorization header value.
///
/// Rejects a missing header, a different scheme, a missing token and anything with extra
/// parts. Comparisons use constant_time_eq afterwards; this function only parses.
pub fn bearer_token(authorization : String?) -> String? {
  match authorization {
    None => None
    Some(value) => {
      let parts = split_whitespace(value)
      if parts.length() != 2 {
        return None
      }
      if !parts[0].equal_ignore_ascii_case(SCHEME) {
        return None
      }
      Some(parts[1])
    }
  }
}

///|
/// The shared bearer token, which is the single operator's identity.
pub fn token_identity(
  settings : AuthSettings,
  get_header : (String) -> String?,
) -> Result[Identity, Unauthorized] {
  match bearer_token(get_header("Authorization")) {
    Some(token) if constant_time_eq_str(token, settings.token) =>
      Ok(Identity::new(settings.token_user))
    _ => Err(Unauthorized::bearer("missing or invalid bearer token"))
  }
}

///|
/// Authenticate one request path.
///
/// Ok(None) means the path is public (GET /api/health or the page shell) and no identity is
/// attached. Ok(Some(identity)) is an authenticated API request. Err is the 401 the server
/// renders. `get_header` looks up a request header by name and must be case-insensitive on
/// the header name, as HTTP requires and as MoonBack's Headers::get is.
///
/// The middleware covers unknown paths too: the caller authenticates before it asks the
/// router, so an unauthenticated caller cannot tell 401 from 404.
pub fn authenticate_request(
  settings : AuthSettings,
  path : String,
  get_header : (String) -> String?,
) -> Result[Identity?, Unauthorized] {
  if is_public_path(path) {
    return Ok(None)
  }
  match token_identity(settings, get_header) {
    Ok(identity) => Ok(Some(identity))
    Err(failure) => Err(failure)
  }
}

///|
/// Validate a user name with the rules every user-name source shares.
///
/// A user name is bounded, non-blank and free of control characters. It becomes a file's
/// content (<session>/owner), an environment value passed to a session's gateway
/// (LIMES_LEDGER_OWNER) and a launch-record field, so the bounds are not cosmetic: a newline
/// would forge an extra line in an append-only file, and an unbounded name would make a
/// launch record arbitrarily large.
pub fn validate_user_name(
  user : String,
  source : String,
) -> Result[Unit, String] {
  if is_blank(user) {
    return Err("\{source}: a user name must not be blank")
  }
  if utf8_len(user) > MAX_SUBJECT_BYTES {
    return Err(
      "\{source}: a user name must be at most \{MAX_SUBJECT_BYTES} bytes, got \{debug_quote(user)}",
    )
  }
  for char in user.iter() {
    if char.is_control() {
      return Err(
        "\{source}: a user name must not contain control characters (a newline would forge a line in an append-only record), got \{debug_quote(user)}",
      )
    }
  }
  Ok(())
}
