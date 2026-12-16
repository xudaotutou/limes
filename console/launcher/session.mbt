///|
/// Session-id validation, id generation, and deterministic handles.
///
/// The id rules restate `crates/console/src/ids.rs` so the launcher package can be
/// used and tested without `console/core`. An adapter that already calls
/// `core.validate_session_id` gets the same answers; see README.md.

///|
/// Accept an id only when it is exactly one ordinary path component.
pub fn validate_session_id(id : String) -> Result[Unit, String] {
  if id.length() == 0 {
    return Err("a session id must not be empty")
  }
  if id.trim().length() == 0 {
    return Err("a session id must not be blank")
  }
  if bytes_len(id) > max_session_id_len {
    return Err("a session id must be at most \{max_session_id_len} bytes")
  }
  if id.contains("/") || id.contains("\\") {
    return Err(
      "a session id must not contain a path separator (after decoding)",
    )
  }
  if id.contains("..") {
    return Err(
      "a session id must not contain \"..\" (that would leave the sessions root)",
    )
  }
  if id.has_prefix(".") {
    return Err(
      "a session id must not start with a dot (that names a hidden file)",
    )
  }
  if contains_control(id) {
    return Err("a session id must not contain control characters")
  }
  Ok(())
}

///|
pub fn is_valid_session_id(id : String) -> Bool {
  match validate_session_id(id) {
    Ok(_) => true
    Err(_) => false
  }
}

///|
fn random_hex(count : Int32) -> String {
  let bytes = match @env.rand(count) {
    Some(value) => value
    None => {
      // Not a secret, only a unique suffix: a hex mix of the clock is enough when
      // the platform random source is unavailable.
      let raw = @env.now().to_string(radix=16)
      let mut text = raw
      while text.length() < count * 2 {
        text = text + raw
      }
      return text[0:count * 2].to_owned()
    }
  }
  let buf = StringBuilder()
  for byte in bytes {
    buf.write_string(byte.to_hex())
  }
  buf.to_string()
}

///|
/// A fresh session id: `{unix-seconds}-{6 lowercase hex}`, only `[a-z0-9-]`.
pub fn generate_session_id() -> String {
  while true {
    let id = "\{now_seconds()}-\{random_hex(3)}"
    if is_valid_session_id(id) {
      return id
    }
  }
  ""
}

///|
/// The deterministic names for a session's local containers, agent first.
pub fn container_names(session : String) -> Result[(String, String), String] {
  match validate_session_id(session) {
    Err(error) => Err("invalid session id: \{error}")
    Ok(_) => {
      let agent = container_prefix + session
      let gateway = agent + "-gateway"
      Ok((agent, gateway))
    }
  }
}

///|
/// A handle for a local session with the deterministic container names.
pub fn handle_for_session(session : String) -> Result[SessionHandle, String] {
  match container_names(session) {
    Err(error) => Err(error)
    Ok((agent, gateway)) =>
      Ok(SessionHandle::{
        session,
        backend: backend_local,
        containers: [agent, gateway],
        runtime: Some("podman"),
      })
  }
}

///|
/// A handle rebuilt for the backend that recorded the launch. Names are derived from
/// the validated id, never read out of the record; a tampered record can change which
/// backend is believed, but not which object is touched.
pub fn handle_for_backend(
  session : String,
  backend : String,
) -> Result[SessionHandle, String] {
  match backend {
    "local" => handle_for_session(session)
    "k8s" =>
      match pod_name(session) {
        Ok(pod) =>
          Ok(SessionHandle::{
            session,
            backend: backend_k8s,
            containers: [pod],
            runtime: None,
          })
        Err(error) => Err(error)
      }
    other =>
      Err(
        "session \{debug_quote(session)} was started by backend \{debug_quote(other)}, which this console cannot stop (it knows only \"local\" and \"k8s\")",
      )
  }
}
