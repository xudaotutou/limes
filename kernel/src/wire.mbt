// Pure wire and formatting helpers shared by the loop and the protocol.
//
// They live in this package (not `kernel/loop`) so they can be unit-tested with `moon test`
// without the interface packages or a component: one provider-neutral message, transcript
// (de)serialisation, JSON field readers, the guest's memory trim, and the number formatting
// the status footer shows. Nothing here talks to the host.

///|
/// Append one provider-neutral message.
pub fn message(role : String, content : String) -> Json {
  let m : Map[String, Json] = Map::Map([])
  m.set("role", Json::string(role))
  m.set("content", Json::string(content))
  Json::object(m)
}

///|
/// Serialise a transcript: a JSON array of messages, exactly as memory.write takes it.
pub fn messages_json(msgs : Array[Json]) -> String {
  Json::array(msgs).stringify()
}

///|
/// Parse a transcript, falling back to an empty array when there is nothing usable.
pub fn parse_messages(s : String) -> Array[Json] {
  match parse_messages_opt(s) {
    Some(msgs) => msgs
    None => []
  }
}

///|
/// Parse a transcript, distinguishing "nothing usable" (missing or malformed) from "an
/// empty array", which is a deliberate clear and must be honoured.
pub fn parse_messages_opt(s : String) -> Array[Json]? {
  if s.length() == 0 {
    return None
  }
  let parsed = @json.parse(s) catch { _ => return None }
  if parsed is Array(a) {
    Some(a)
  } else {
    None
  }
}

///|
/// Read one field out of a JSON object; anything that is not an object has no fields.
pub fn field(j : Json, key : String) -> Json? {
  if j is Object(obj) {
    obj.get(key)
  } else {
    None
  }
}

///|
/// Read a string field; a field of another type reads as absent.
pub fn string_field(j : Json, key : String) -> String? {
  match field(j, key) {
    Some(v) => if v is String(s) { Some(s) } else { None }
    None => None
  }
}

///|
/// Read a boolean field; a field of another type reads as absent.
pub fn bool_field(j : Json, key : String) -> Bool? {
  match field(j, key) {
    Some(v) =>
      if v is True {
        Some(true)
      } else if v is False {
        Some(false)
      } else {
        None
      }
    None => None
  }
}

///|
/// Read an integer field; JSON numbers are truncated to Int, non-numbers read as absent.
pub fn int_field(j : Json, key : String) -> Int32? {
  match field(j, key) {
    Some(v) => if v is Number(n, ..) { Some(n.to_int()) } else { None }
    None => None
  }
}

///|
/// Keep the system message and the most recent `keep` messages for an outgoing request
/// view. Never used to rewrite the transcript: on a provider context overflow the loop sends
/// this bounded view for one request and leaves the model's memory file untouched.
pub fn trim(msgs : Array[Json], keep : Int32) -> Array[Json] {
  if keep <= 0 || msgs.length() <= keep + 1 {
    return msgs
  }
  let out : Array[Json] = []
  out.push(msgs[0])
  let start = msgs.length() - keep
  for i in start..<msgs.length() {
    out.push(msgs[i])
  }
  out
}

///|
/// Format a token count the way a human skims it: 18.4k, 1.2M.
pub fn human_tokens(n : Int32) -> String {
  if n >= 1000000 {
    (n / 1000000).to_string() + "." + (n / 100000 % 10).to_string() + "M"
  } else if n >= 1000 {
    (n / 1000).to_string() + "." + (n / 100 % 10).to_string() + "k"
  } else {
    n.to_string()
  }
}

///|
/// Wall time as m/s or h/m, so the model can tell "this took a while" at a glance.
pub fn human_duration(ms : Int64) -> String {
  let secs = (ms / 1000L).to_int()
  if secs >= 3600 {
    (secs / 3600).to_string() + "h" + (secs % 3600 / 60).to_string() + "m"
  } else if secs >= 60 {
    (secs / 60).to_string() + "m" + (secs % 60).to_string() + "s"
  } else {
    secs.to_string() + "s"
  }
}

///|
/// The (name, hint) pairs the prompt renders, zipping parallel lists; a missing hint reads
/// as empty rather than dropping the harness.
pub fn harness_pairs(
  names : Array[String],
  hints : Array[String],
) -> Array[(String, String)] {
  let pairs : Array[(String, String)] = []
  for i in 0..<names.length() {
    let hint = if i < hints.length() { hints[i] } else { "" }
    pairs.push((names[i], hint))
  }
  pairs
}

///|
/// Comma-joined harness names, for the line that says what this run offers.
pub fn harness_names(names : Array[String]) -> String {
  let mut text = ""
  for i in 0..<names.length() {
    if i > 0 {
      text = text + ", "
    }
    text = text + names[i]
  }
  text
}
