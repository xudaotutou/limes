///|
/// Kubernetes naming and ownership labels: deterministic DNS-1123 Pod names and
/// session label values, and the three-label check that guards status/stop/diagnose.

///|
/// 8 lowercase hex characters from a stable (FNV-1a) hash of the whole id. Deliberately
/// not a runtime-seeded hash: a Pod name must be rebuildable by every later build.
fn stable_hash_hex(value : String) -> String {
  let mut hash : UInt64 = 0xcbf29ce484222325
  let prime : UInt64 = 0x100000001b3
  for byte in @utf8.encode(value) {
    hash = hash ^ byte.to_uint64()
    hash = hash * prime
  }
  let mut text = hash.to_string(radix=16)
  while text.length() < 16 {
    text = "0" + text
  }
  text[0:8].to_owned()
}

///|
/// Lowercase, keep ASCII `[a-z0-9]`, turn everything else into `-`, trim, cap at
/// `max` with a stable hash suffix. ASCII in, ASCII out.
fn dns_escape(value : String, max : Int32) -> String {
  let buf = StringBuilder()
  for c in value {
    let lower = c.to_ascii_lowercase()
    if lower.is_ascii_lowercase() || lower.is_ascii_digit() {
      buf.write_char(lower)
    } else {
      buf.write_char('-')
    }
  }
  let mut out = buf.to_string().trim(chars="-").to_owned()
  if out.length() == 0 {
    out = "session"
  }
  if out.length() > max {
    let digest = stable_hash_hex(value)
    let mut keep = max - (digest.length() + 1)
    if keep < 1 {
      keep = 1
    }
    let prefix = out[0:keep].to_owned().trim_end(chars="-").to_owned()
    out = prefix + "-" + digest
  }
  out
}

///|
/// The Pod name for a session: `limes-<session>`, a legal DNS-1123 label of at most
/// 63 characters. Ids the API accepts but DNS does not get a stable lowercase/`-`
/// form; a long id keeps a readable prefix plus a stable hash suffix.
pub fn pod_name(session : String) -> Result[String, String] {
  match validate_session_id(session) {
    Err(error) => Err("invalid session id: \{error}")
    Ok(_) => {
      let room = 63 - pod_prefix.length()
      Ok(pod_prefix + dns_escape(session, room))
    }
  }
}

///|
/// The `limes/session` label value for a session (DNS-1123-safe, like the Pod name).
pub fn session_label_value(session : String) -> Result[String, String] {
  match validate_session_id(session) {
    Err(error) => Err("invalid session id: \{error}")
    Ok(_) => Ok(dns_escape(session, 63))
  }
}

///|
/// A Kubernetes DNS-1123 label: lowercase alphanumerics and `-`, alphanumeric at both
/// ends, at most 63 characters.
pub fn valid_dns1123_label(name : String) -> Bool {
  if name.length() == 0 || name.length() > 63 {
    return false
  }
  let first = name.get_char(0)
  let last = name.get_char(name.length() - 1)
  let first_ok = match first {
    Some(c) => c.is_ascii_alphabetic() || c.is_ascii_digit()
    None => false
  }
  let last_ok = match last {
    Some(c) => c.is_ascii_alphabetic() || c.is_ascii_digit()
    None => false
  }
  if !first_ok || !last_ok {
    return false
  }
  for c in name {
    if !(c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-') {
      return false
    }
  }
  true
}

///|
/// A Kubernetes DNS-1123 subdomain: dot-separated labels, at most 253 characters.
pub fn valid_dns1123_subdomain(name : String) -> Bool {
  if name.length() == 0 || name.length() > 253 {
    return false
  }
  for label in name.split(".") {
    if !valid_dns1123_label(label.to_owned()) {
      return false
    }
  }
  true
}

///|
/// The Pod a handle names, after checking it is exactly the one this session derives.
pub fn expected_pod_name(handle : SessionHandle) -> Result[String, String] {
  if handle.backend != backend_k8s {
    return Err(
      "session \{debug_quote(handle.session)} was started by backend \{debug_quote(handle.backend)}, not k8s; refusing to treat it as a Pod",
    )
  }
  let expected = match pod_name(handle.session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if handle.containers.length() == 0 {
    return Err("session \{debug_quote(handle.session)} has no Pod to act on")
  }
  let actual = handle.containers[0]
  if actual == expected {
    Ok(expected)
  } else {
    Err(
      "the handle names Pod \{debug_quote(actual)}, but session \{debug_quote(handle.session)} can only own \{debug_quote(expected)}; refusing to act on a Pod this scheme did not name",
    )
  }
}

///|
/// Refuse to act on a Pod that does not carry all three of this console's labels.
/// Checked before status/stop/diagnose trust anything in the object.
pub fn verify_managed_pod(
  pod : Json,
  session : String,
  expected_pod : String,
) -> Result[Unit, String] {
  let name = match json_path_string(pod, ["metadata", "name"]) {
    Some(value) => value
    None => ""
  }
  if name != expected_pod {
    return Err(
      "refusing to act on Pod \{debug_quote(name)}: the handle expects \{debug_quote(expected_pod)} for session \{debug_quote(session)}",
    )
  }
  let expected_session = match session_label_value(session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let labels = match json_path(pod, ["metadata", "labels"]) {
    Some(value) => json_object(value)
    None => None
  }
  let mut owned = false
  match labels {
    Some(map) => {
      let app_ok = match map.get(app_name_label) {
        Some(String(value)) => value == app_name
        _ => false
      }
      let managed_ok = match map.get(managed_by_label) {
        Some(String(value)) => value == managed_by
        _ => false
      }
      let session_ok = match map.get(session_label) {
        Some(String(value)) => value == expected_session
        _ => false
      }
      owned = app_ok && managed_ok && session_ok
    }
    None => ()
  }
  if owned {
    Ok(())
  } else {
    Err(
      "refusing to act on Pod \{debug_quote(name)}: it does not carry this console's labels (\{app_name_label}=\{app_name}, \{managed_by_label}=\{managed_by}, \{session_label}=\{expected_session}); a Pod another controller owns is not ours to stop",
    )
  }
}
