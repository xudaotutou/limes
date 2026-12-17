//! A small, deliberate bridge from an external protocol to one limes session.
//!
//! The edge never runs a model and never owns a tool loop. It creates a session through the
//! console's existing operator API, waits for that session to finish, and returns the final
//! assistant text plus the session's own usage numbers. The limes loop remains the only place
//! where strategy, memory, tools and time are decided.

///|
pub suberror TaskFailed {
  TaskFailed(String)
}

///|
pub fn TaskFailed::message(self : TaskFailed) -> String {
  match self {
    TaskFailed(message) => message
  }
}

///|
/// What one external request became, as far as the edge is allowed to know.
pub(all) struct TaskResult {
  session : String
  text : String
  input_tokens : Int32?
  output_tokens : Int32?
  cached_tokens : Int32?
  cost_usd : Double?
}

///|
/// The console URL and the single operator bearer token. The token is the only credential
/// this process needs; the console still owns the provider key and the broker credentials.
pub(all) struct TaskRunner {
  console_url : String
  bearer : String
  model : String?
  poll_millis : Int32
  timeout_millis : Int32
}

///|
pub fn TaskRunner::new(
  console_url~ : String,
  bearer~ : String,
  model~ : String = "",
  poll_millis~ : Int32 = 250,
  timeout_millis~ : Int32 = 900_000,
) -> TaskRunner {
  {
    console_url: trim_trailing_slash(console_url),
    bearer,
    model: if model.length() > 0 {
      Some(model)
    } else {
      None
    },
    poll_millis: if poll_millis > 0 {
      poll_millis
    } else {
      250
    },
    timeout_millis: if timeout_millis > 0 {
      timeout_millis
    } else {
      900_000
    },
  }
}

///|
fn trim_trailing_slash(url : String) -> String {
  if url.has_suffix("/") {
    url[:url.length() - 1].to_owned()
  } else {
    url
  }
}

///|
fn TaskRunner::request_headers(self : TaskRunner) -> Array[(String, String)] {
  [
    ("content-type", "application/json"),
    ("accept", "application/json"),
    ("authorization", "Bearer " + self.bearer),
  ]
}

///|
fn json_field(obj : @json.Json, key : String) -> @json.Json? {
  match obj {
    @json.Json::Object(map) => map.get(key)
    _ => None
  }
}

///|
fn json_string_field(obj : @json.Json, key : String) -> String? {
  match json_field(obj, key) {
    Some(@json.Json::String(value)) => Some(value)
    _ => None
  }
}

///|
fn json_int_field(obj : @json.Json, key : String) -> Int32? {
  match json_field(obj, key) {
    Some(@json.Json::Number(value, ..)) => Some(value.to_int())
    _ => None
  }
}

///|
fn json_double_field(obj : @json.Json, key : String) -> Double? {
  match json_field(obj, key) {
    Some(@json.Json::Number(value, ..)) => Some(value)
    _ => None
  }
}

///|
fn session_id_of(created : @json.Json) -> String raise TaskFailed {
  match json_string_field(created, "session") {
    Some(session) if session.length() > 0 => session
    _ => raise TaskFailed("the console did not return a session id")
  }
}

///|
/// The message text a chat completion becomes. This is a transport translation, not a plan:
/// the whole conversation is handed to the limes task as context, and the model inside the
/// session decides what to do with it.
fn conversation_text(messages : Array[@moonmuse.Message]) -> String {
  let lines : Array[String] = []
  for message in messages {
    let role = message.role.code()
    let content = message.text_content(separator="\n")
    if content.length() > 0 {
      lines.push("[" + role + "]\n" + content)
    }
  }
  lines.join("\n\n")
}

///|
fn events_text(events : @json.Json) -> String {
  match events {
    @json.Json::Array(items) => {
      let mut last = ""
      for item in items {
        if json_string_field(item, "kind") == Some("model") {
          match json_string_field(item, "detail") {
            Some(text) => last = text
            None => ()
          }
        }
      }
      last
    }
    _ => ""
  }
}

///|
async fn detail_text(
  detail : @json.Json,
  events_url : String,
  headers : Array[(String, String)],
  timeout : Int32,
) -> String {
  let summary = match json_string_field(detail, "summary") {
    Some(text) if text.length() > 0 => Some(text)
    _ => None
  }
  match summary {
    Some(text) => text
    None => {
      let response = @moonfetch.get(events_url, headers~, timeout~) catch {
        _ => return ""
      }
      if !response.is_success() {
        return ""
      }
      let parsed = @json.parse(response.text()) catch { _ => return "" }
      events_text(parsed)
    }
  }
}

///|
/// Return a copy with a model override for one request. The edge does not pick models; this
/// forwards the name the external client put in its request to the console's existing
/// `model` field.
pub fn TaskRunner::with_model(self : TaskRunner, model : String) -> TaskRunner {
  { ..self, model: Some(model), }
}

///|
/// Run one task and wait for the session to finish. A failed or stopped session is an error,
/// never a fabricated assistant answer.
pub async fn TaskRunner::run(
  self : TaskRunner,
  task : String,
) -> TaskResult raise TaskFailed {
  if task.trim().length() == 0 {
    raise TaskFailed("the task is empty")
  }
  let fields : Map[String, @json.Json] = Map([])
  fields["task"] = @json.Json::string(task)
  match self.model {
    Some(model) if model.trim().length() > 0 && model != "limes" =>
      fields["model"] = @json.Json::string(model)
    _ => ()
  }
  let body = @json.Json::object(fields).stringify()
  let created = @moonfetch.post(
    self.console_url + "/api/sessions",
    body=@moonfetch.Body::Text(body),
    headers=self.request_headers(),
    timeout=self.timeout_millis,
  ) catch {
    error =>
      raise TaskFailed("cannot reach the limes console: " + error.to_string())
  }
  if !created.is_success() {
    raise TaskFailed(
      "the limes console refused the session: HTTP " +
      created.status.to_string() +
      " " +
      created.text(),
    )
  }
  let created_json = @json.parse(created.text()) catch {
    _ =>
      raise TaskFailed("the console returned non-JSON when creating a session")
  }
  let session = session_id_of(created_json)
  let detail_url = self.console_url + "/api/sessions/" + session
  let events_url = detail_url + "/events"
  let attempts = self.timeout_millis / self.poll_millis
  let mut attempt = 0
  while attempt < attempts {
    attempt = attempt + 1
    let detail = @moonfetch.get(
      detail_url,
      headers=self.request_headers(),
      timeout=self.timeout_millis,
    ) catch {
      error =>
        raise TaskFailed("cannot read the limes session: " + error.to_string())
    }
    // A session becomes visible as soon as the launch record exists; the meta file may lag.
    if detail.status == 404 {
      @async.sleep(self.poll_millis)
      continue
    }
    if !detail.is_success() {
      raise TaskFailed(
        "cannot read the limes session: HTTP " +
        detail.status.to_string() +
        " " +
        detail.text(),
      )
    }
    let parsed = @json.parse(detail.text()) catch {
      _ => raise TaskFailed("the console returned non-JSON for the session")
    }
    let status = json_string_field(parsed, "status").unwrap_or("unknown")
    if status == "running" || status == "starting" || status == "queued" {
      @async.sleep(self.poll_millis)
      continue
    }
    if status == "failed" || status == "stopped" || status == "cancelled" {
      let reason = match json_string_field(parsed, "summary") {
        Some(value) if value.length() > 0 => ": " + value
        _ => ""
      }
      raise TaskFailed("the limes session ended with status " + status + reason)
    }
    let text = detail_text(
      parsed,
      events_url,
      self.request_headers(),
      self.timeout_millis,
    ) catch {
      _ => ""
    }
    if text.trim().length() == 0 {
      raise TaskFailed("the limes session finished without a model reply")
    }
    return {
      session,
      text,
      input_tokens: json_int_field(parsed, "in_tokens"),
      output_tokens: json_int_field(parsed, "out_tokens"),
      cached_tokens: json_int_field(parsed, "cached_tokens"),
      cost_usd: json_double_field(parsed, "cost_usd"),
    }
  }
  raise TaskFailed("the limes session did not finish before the edge timeout")
}
