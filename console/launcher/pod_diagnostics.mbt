///|
/// Mapping a Kubernetes Pod object to the console's status, failure diagnostics and
/// bounded event list. Only status fields are read; the Pod spec, environment and
/// Secret references are never copied.

///|
fn is_json_object(value : Json) -> Bool {
  value is Object(_)
}

///|
/// The exit code of a terminated container in a Pod object, if the API server
/// reported one.
pub fn terminated_exit_code(pod : Json, container : String) -> Int32? {
  let statuses = match json_path(pod, ["status", "containerStatuses"]) {
    Some(value) => json_array(value)
    None => None
  }
  match statuses {
    Some(items) =>
      for item in items {
        if json_path_string(item, ["name"]) == Some(container) {
          return json_path_int32(item, ["state", "terminated", "exitCode"])
        }
      }
    None => ()
  }
  None
}

///|
/// Map a Pod object to the console's three-valued status vocabulary. `Pending` counts
/// as running; `Succeeded`/`Failed` carry the agent container's terminated exit code,
/// falling back to 0/1; everything else is Unknown.
pub fn status_from_pod(pod : Json) -> SessionStatus {
  let phase = match json_path_string(pod, ["status", "phase"]) {
    Some(value) => value
    None => ""
  }
  match phase {
    "Pending" | "Running" => SessionStatus::Running
    "Succeeded" =>
      match terminated_exit_code(pod, agent_container) {
        Some(code) => SessionStatus::Exited(code)
        None => SessionStatus::Exited(0)
      }
    "Failed" =>
      match terminated_exit_code(pod, agent_container) {
        Some(code) => SessionStatus::Exited(code)
        None => SessionStatus::Exited(1)
      }
    _ => SessionStatus::Unknown
  }
}

///|
fn bounded_string(value : String?) -> String? {
  match value {
    Some(text) if text.length() > 0 =>
      Some(truncate_text(text, diagnostic_message_limit))
    _ => None
  }
}

///|
/// Parse one `status.containerStatuses` entry into the console's bounded shape.
/// Returns the diagnostic and whether this container's state counts as a failure.
pub fn container_diagnostic(
  name : String,
  status : Json,
) -> (ContainerDiagnostic, Bool) {
  let state = match json_get(status, "state") {
    Some(value) => value
    None => Json::null()
  }
  match json_get(state, "waiting") {
    Some(waiting) if is_json_object(waiting) => {
      let reason = bounded_string(json_get_string(waiting, "reason"))
      let failed = match reason {
        Some(value) =>
          value != "ContainerCreating" && value != "PodInitializing"
        None => false
      }
      return (
        ContainerDiagnostic::{
          name,
          state: "waiting",
          reason,
          exit_code: None,
          message: bounded_string(json_get_string(waiting, "message")),
        },
        failed,
      )
    }
    _ => ()
  }
  match json_get(state, "terminated") {
    Some(terminated) if is_json_object(terminated) => {
      let reason = bounded_string(json_get_string(terminated, "reason"))
      let exit_code = match json_get(terminated, "exitCode") {
        Some(value) => json_int32(value)
        None => None
      }
      let failed_by_code = match exit_code {
        Some(code) => code != 0
        None => false
      }
      let failed_by_reason = match reason {
        Some(value) => value != "Completed" && value != "Succeeded"
        None => false
      }
      return (
        ContainerDiagnostic::{
          name,
          state: "terminated",
          reason,
          exit_code,
          message: bounded_string(json_get_string(terminated, "message")),
        },
        failed_by_code || failed_by_reason,
      )
    }
    _ => ()
  }
  match json_get(state, "running") {
    Some(running) if is_json_object(running) =>
      return (
        ContainerDiagnostic::{
          name,
          state: "running",
          reason: None,
          exit_code: None,
          message: None,
        },
        false,
      )
    _ => ()
  }
  (
    ContainerDiagnostic::{
      name,
      state: "unknown",
      reason: None,
      exit_code: None,
      message: None,
    },
    false,
  )
}

///|
/// Build a failure diagnostic from a Pod object's `status` only, or None when nothing
/// failed. Failure means the phase is Failed, or an agent/gateway container is waiting
/// for a reason other than the ordinary startup ones, or is terminated with a non-zero
/// exit code / a reason other than Completed/Succeeded.
pub fn diagnostics_from_pod(pod : Json) -> SessionDiagnostics? {
  let phase = json_path_string(pod, ["status", "phase"])
  let statuses = match json_path(pod, ["status", "containerStatuses"]) {
    Some(value) => json_array(value)
    None => None
  }
  let containers : Array[ContainerDiagnostic] = []
  let mut failed = match phase {
    Some(value) => value == "Failed"
    None => false
  }
  for name in [agent_container, gateway_container] {
    match statuses {
      Some(items) => {
        let mut found : Json? = None
        for item in items {
          if json_get_string(item, "name") == Some(name) {
            found = Some(item)
            break
          }
        }
        match found {
          Some(status) => {
            let (diagnostic, container_failed) = container_diagnostic(
              name, status,
            )
            failed = failed || container_failed
            containers.push(diagnostic)
          }
          None => ()
        }
      }
      None => ()
    }
  }
  if !failed {
    return None
  }
  Some(SessionDiagnostics::{ phase, exit_code: None, containers, events: [], })
}

///|
/// Does this event belong to `pod`? An event without an `involvedObject` is kept
/// because the query was already scoped to the Pod; one that names another object is not.
pub fn event_matches_pod(event : Json, pod : String) -> Bool {
  match json_path_string(event, ["involvedObject", "name"]) {
    Some(name) => if name != pod { return false }
    None => ()
  }
  match json_path_string(event, ["involvedObject", "kind"]) {
    Some(kind) => if kind != "Pod" { return false }
    None => ()
  }
  true
}

///|
/// The timestamp of a Pod event, trying the fields Kubernetes uses across versions.
pub fn pod_event_time(event : Json) -> String? {
  let paths : Array[Array[String]] = [
    ["lastTimestamp"],
    ["eventTime"],
    ["series", "lastObservedTime"],
    ["firstTimestamp"],
    ["metadata", "creationTimestamp"],
  ]
  for path in paths {
    match json_path_string(event, path) {
      Some(text) if text.length() > 0 => return Some(text)
      _ => ()
    }
  }
  None
}

///|
#derive(Eq, Debug)
struct TimedEvent {
  time : String
  event : PodEventDiagnostic
}

///|
/// Parse a `kubectl get events -o json` answer into at most
/// `diagnostic_events_limit` events, newest retained entries winning when timestamps
/// exist. A bare array is accepted as well as the `{items: [...]}` list.
pub fn parse_pod_events(
  value : Json,
  pod : String,
) -> Array[PodEventDiagnostic] {
  let items : Array[Json] = match value {
    Array(items) => items
    Object(map) =>
      match map.get("items") {
        Some(Array(items)) => items
        _ => return []
      }
    _ => return []
  }
  let parsed : Array[TimedEvent] = []
  for item in items {
    if !event_matches_pod(item, pod) {
      continue
    }
    let event_type = match bounded_string(json_get_string(item, "type")) {
      Some(text) => text
      None => ""
    }
    let reason = match bounded_string(json_get_string(item, "reason")) {
      Some(text) => text
      None => ""
    }
    let message = match bounded_string(json_get_string(item, "message")) {
      Some(text) => text
      None => ""
    }
    if event_type.length() == 0 && reason.length() == 0 && message.length() == 0 {
      continue
    }
    let time = match pod_event_time(item) {
      Some(text) => text
      None => ""
    }
    parsed.push(TimedEvent::{
      time,
      event: PodEventDiagnostic::{ event_type, reason, message, },
    })
  }
  parsed.sort_by((left, right) => left.time.compare(right.time))
  let limit = diagnostic_events_limit
  let mut skip = 0
  if parsed.length() > limit {
    skip = parsed.length() - limit
  }
  let events : Array[PodEventDiagnostic] = []
  for i in skip..<parsed.length() {
    events.push(parsed[i].event)
  }
  events
}

///|
/// kubectl's "no such object" error, which is "already gone", not a failure.
pub fn is_not_found(stderr : String) -> Bool {
  let lowered = stderr.to_lower()
  lowered.contains("notfound") || lowered.contains("not found")
}
