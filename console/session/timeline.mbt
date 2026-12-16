///|
/// A session's timeline: its transcript, its exec record and its task ledger, merged into
/// readable events.
///
/// The sources are independent append-only files with no shared clock, so the merge is by
/// source order: the transcript first in its own order, then `exec.jsonl` sorted by the
/// timestamp it records (the session's own commands first, then each sub-agent's, ties in
/// insertion order), then the task ledger in its own order. `Event::seq` is the index in
/// that merged list and is absolute, so paging with `since` composes.
///
/// Nothing here fails: a torn last line, a missing file and a message with an unexpected
/// shape are all skipped or defaulted. A live session is being written while this runs.

///|
/// One row of a session's timeline.
#derive(Eq, Debug)
pub(all) struct Event {
  /// Position in the merged timeline, 0-based. Absolute: paging with `since` does not
  /// renumber.
  seq : Int32
  /// What kind of event this is.
  kind : EventKind
  /// The event in the words a person reads: transcript content as-is, an exec command
  /// phrased by the crate, and task events phrased by the crate.
  detail : String
  /// The timestamp the source recorded, when it records one (`epoch:<secs>`). The
  /// transcript does not record one today; exec records and some ledger lines do.
  at : String?
}

///|
/// The vocabulary a timeline row can have.
///
/// `Task` is a background task starting (or still running) and `Done` is one reaching a
/// terminal state; the rest map the transcript roles the guest writes.
#derive(Eq, Compare, Debug)
pub(all) enum EventKind {
  /// The transcript's system prompt.
  System
  /// A model reply.
  Model
  /// A turn's tool output (the `user` role in the transcript).
  Tool
  /// A person's line, from a `[human] ...` transcript message.
  Human
  /// The guest's per-turn status line (`[turn N | ...]`).
  Status
  /// A background task starting or still running.
  Task
  /// A background task ending, or any other terminal note.
  Done
  /// A message whose role the crate does not know.
  Unknown
}

///|
/// The lowercase name, as used on screen and in the console's JSON.
pub fn EventKind::as_str(self : EventKind) -> String {
  match self {
    System => "system"
    Model => "model"
    Tool => "tool"
    Human => "human"
    Status => "status"
    Task => "task"
    Done => "done"
    Unknown => "unknown"
  }
}

///|
pub impl Show for EventKind with fn to_string(self : EventKind) -> String {
  self.as_str()
}

///|
pub extend EventKind with Show::{to_string}

///|
/// The file fingerprint the timeline cache compares: `(length, mtime_ms)` for the
/// transcript, the task ledger and the exec record, in that order. Missing files
/// fingerprint as zeroes.
#derive(Eq, Debug)
pub(all) struct SourceStamp {
  transcript_len : UInt64
  transcript_mtime : UInt64
  ledger_len : UInt64
  ledger_mtime : UInt64
  exec_len : UInt64
  exec_mtime : UInt64
}

///|
/// The whole timeline, or the part of it after `since`. `since` is the last `seq` the
/// caller has already seen: every returned event has a greater `seq`, and its `seq`
/// values stay absolute.
fn build_timeline(session : Session, since : Int32?) -> Array[Event] {
  let merged : Array[Event] = []
  for event in transcript_events(session.transcript_path()) {
    merged.push(event)
  }
  for event in exec_events(session.dir) {
    merged.push(event)
  }
  for event in ledger_events(session.dir) {
    merged.push(event)
  }
  let out : Array[Event] = []
  let length = merged.length()
  for index in 0..<length {
    let keep = match since {
      Some(last_seen) => index > last_seen
      None => true
    }
    if keep {
      let event = merged[index]
      out.push({
        seq: index,
        kind: event.kind,
        detail: event.detail,
        at: event.at,
      })
    }
  }
  out
}

///|
/// The transcript: `memory/transcript.json` (or the legacy name, resolved by the
/// caller), a JSON array of `{role, content}` messages.
///
/// A transcript being renamed into place mid-read parses as garbage; treat it as empty
/// rather than as an error, and the next tick picks it up.
fn transcript_events(path : String) -> Array[Event] {
  let out : Array[Event] = []
  let text = match read_text_strict(path) {
    Some(text) => text
    None => return out
  }
  let parsed = match parse_json(text) {
    Some(parsed) => parsed
    None => return out
  }
  match parsed {
    @json.Json::Array(messages) =>
      for message in messages {
        let role = json_string_field(message, "role").unwrap_or("?")
        let content = content_text(json_field(message, "content"))
        let trimmed = trim_start_ws(content)
        let kind = if role == "system" {
          System
        } else if role == "assistant" {
          Model
        } else if role == "user" && trimmed.has_prefix("[human]") {
          Human
        } else if role == "user" && trimmed.has_prefix("[turn ") {
          Status
        } else if role == "user" {
          Tool
        } else {
          Unknown
        }
        let detail = if kind == Human {
          // Strip the guest's `[human] ` transport prefix and the whitespace after it;
          // trailing whitespace is content and stays.
          let rest = match trimmed.strip_prefix("[human]") {
            Some(view) => view
            None => trimmed
          }
          trim_start_view(rest).to_owned()
        } else {
          content
        }
        out.push({ seq: 0, kind, detail, at: None, })
      }
    _ => ()
  }
  out
}

///|
/// The message content as text. The guest writes strings; a provider-shaped array of
/// content blocks is flattened so a future format change does not blank the timeline;
/// any other JSON value is rendered the way serde_json's `Display` renders it.
fn content_text(value : @json.Json) -> String {
  match value {
    @json.Json::String(text) => text
    @json.Json::Array(blocks) => {
      let mut out = ""
      for block in blocks {
        let piece = match json_string_field(block, "text") {
          Some(text) => Some(text)
          None => json_string_field(block, "content")
        }
        match piece {
          Some(piece) => {
            if !out.is_empty() {
              out = out + "\n"
            }
            out = out + piece
          }
          None => ()
        }
      }
      out
    }
    @json.Json::Null => ""
    other => json_display(other)
  }
}

///|
/// What the host actually ran, from `exec.jsonl`.
///
/// The transcript says what the model *believed* it did; this is the host's own record,
/// in the order it ran things. It goes after the transcript events and before task
/// bookkeeping because a command is what a turn does. The session's own commands come
/// first, then each sub-agent's (agents sorted by directory name), merged chronologically
/// by the timestamp the record carries; equal timestamps keep insertion order (Rust's
/// stable `sort_by_key`).
fn exec_events(dir : String) -> Array[Event] {
  let events : Array[Event] = []
  collect_exec(dir, None, events)
  match list_dir_names(join_path(dir, "agents")) {
    Some(names) => {
      let agents : Array[String] = []
      for name in names {
        let agent = join_path(join_path(dir, "agents"), name)
        if path_is_dir(agent) {
          agents.push(agent)
        }
      }
      // Rust sorts the agent paths lexicographically by bytes; MoonBit's Array::sort
      // uses shortlex Compare, so name the comparison explicitly.
      agents.sort_by(fn(left, right) { compare_utf8(left, right) })
      for agent in agents {
        collect_exec(agent, Some(path_basename(agent)), events)
      }
    }
    None => ()
  }
  events
  .mut_view()
  .stable_sort_by(fn(left, right) {
    event_epoch(left.at).compare(event_epoch(right.at))
  })
  events
}

///|
/// The `epoch:<secs>` timestamp of an event as a sort key, or 0 when absent or
/// unparsable. Rust accepts a leading '+' on `u64` here; so does this.
fn event_epoch(at : String?) -> UInt64 {
  match at {
    Some(text) =>
      match text.strip_prefix("epoch:") {
        Some(rest) => {
          let digits = match rest.strip_prefix("+") {
            Some(view) => view.to_owned()
            None => rest.to_owned()
          }
          match parse_u64_decimal(digits) {
            Some(seconds) => seconds
            None => 0UL
          }
        }
        None => 0UL
      }
    None => 0UL
  }
}

///|
/// One file's lines, with an optional `[agent-N] ` prefix so a reader knows who ran it.
fn collect_exec(dir : String, who : String?, events : Array[Event]) -> Unit {
  let text = match read_text_strict(join_path(dir, "exec.jsonl")) {
    Some(text) => text
    None => return
  }
  for raw in text.split("\n") {
    let line = raw.trim(chars=WHITESPACE)
    if line.is_empty() {
      continue
    }
    // A line that does not parse is skipped rather than failing the whole timeline.
    let value = match parse_json(line.to_owned()) {
      Some(value) => value
      None => continue
    }
    let shell = json_string_field(value, "shell").unwrap_or("")
    let exit = json_i64(json_field(value, "exit"))
    let duration = json_u64(json_field(value, "duration_ms")).unwrap_or(0UL)
    let mut detail = "$ " + shell
    match exit {
      Some(code) =>
        detail = detail +
          " → exit " +
          code.to_string() +
          ", " +
          duration.to_string() +
          " ms"
      None => detail = detail + " → started in the background"
    }
    if json_bool_field(value, "stopped_early").unwrap_or(false) {
      detail = detail + ", stopped early"
    }
    match who {
      Some(who) => detail = "[" + who + "] " + detail
      None => ()
    }
    let at = match json_u64(json_field(value, "ts")) {
      Some(ts) => Some("epoch:" + ts.to_string())
      None => None
    }
    events.push({ seq: 0, kind: Tool, detail, at, })
  }
}

///|
/// The task ledger, `log/tasks/index.jsonl`, phrased for a person.
fn ledger_events(dir : String) -> Array[Event] {
  let out : Array[Event] = []
  let path = join_path(join_path(join_path(dir, "log"), "tasks"), "index.jsonl")
  let text = match read_text_strict(path) {
    Some(text) => text
    None => return out
  }
  for raw in text.split("\n") {
    let line = raw.trim(chars=WHITESPACE)
    if line.is_empty() {
      continue
    }
    // A torn last line from a crash is skipped; the rest of the ledger is still true.
    let record = match parse_json(line.to_owned()) {
      Some(record) => record
      None => continue
    }
    let id = match json_u64(json_field(record, "id")) {
      Some(id) => id
      None => continue
    }
    let task = json_string_field(record, "kind").unwrap_or("shell")
    // The ledger's "at" is a path, not a time; only a "ts" field would be a timestamp.
    let at = match json_u64(json_field(record, "ts")) {
      Some(ts) => Some("epoch:" + ts.to_string())
      None => None
    }
    let id_text = id.to_string()
    match json_string_field(record, "event") {
      Some(event) =>
        if event == "start" {
          out.push({
            seq: 0,
            kind: Task,
            detail: task + " task " + id_text + " started",
            at,
          })
        } else if event == "end" {
          let state = json_string_field(record, "state").unwrap_or("running")
          if state == "done" {
            let exit = match json_u64(json_field(record, "exit")) {
              Some(code) => " (exit " + code.to_string() + ")"
              None => ""
            }
            out.push({
              seq: 0,
              kind: Done,
              detail: task + " task " + id_text + " done" + exit,
              at,
            })
          } else if state == "failed" {
            let error = json_string_field(record, "error").unwrap_or(
              "unknown error",
            )
            out.push({
              seq: 0,
              kind: Done,
              detail: task + " task " + id_text + " failed: " + error,
              at,
            })
          } else if state == "cancelled" {
            out.push({
              seq: 0,
              kind: Done,
              detail: task + " task " + id_text + " cancelled",
              at,
            })
          } else {
            out.push({
              seq: 0,
              kind: Task,
              detail: task + " task " + id_text + " " + state,
              at,
            })
          }
        }
      None => ()
    }
  }
  out
}

///|
/// The merged timeline, re-read only when a source file changed.
///
/// The console and `limes watch` poll the same way — a stat + a parse per tick — and
/// this keeps that cheap without hiding a change. A torn read is impossible to cache
/// wrongly because length *and* mtime are both part of the fingerprint (the same
/// millisecond-resolution pair the Rust reader uses).
pub struct TimelineCache {
  mut stamp : SourceStamp?
  mut cached_events : Array[Event]
}

///|
pub fn TimelineCache::new() -> TimelineCache {
  { stamp: None, cached_events: [], }
}

///|
pub impl Default for TimelineCache with fn default() {
  TimelineCache::new()
}

///|
/// The whole timeline, from the cache when no source file changed.
pub fn TimelineCache::events(
  self : TimelineCache,
  session : Session,
) -> ArrayView[Event] {
  let stamp = session.source_stamp()
  let stale = match self.stamp {
    Some(cached) => cached != stamp
    None => true
  }
  if stale {
    self.cached_events = session.timeline(None)
    self.stamp = Some(stamp)
  }
  self.cached_events.exact_view()
}

///|
/// The events after `since`, from the cache when it is current.
pub fn TimelineCache::since(
  self : TimelineCache,
  session : Session,
  since : Int32?,
) -> Array[Event] {
  let events = self.events(session)
  match since {
    Some(last_seen) => events.filter(fn(event) { event.seq > last_seen })
    None => events.to_owned()
  }
}

///|
/// Drop the cached timeline; the next call re-reads.
pub fn TimelineCache::invalidate(self : TimelineCache) -> Unit {
  self.stamp = None
  self.cached_events = []
}
