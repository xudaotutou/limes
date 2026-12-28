// The agent logic. It is an ordinary MoonBit library so it can be unit-tested without
// a component, and the generated package is a thin ABI shim over it.
//
// Nothing here trusts the model. The reply is parsed into typed values, validated and
// compiled into one canonical action; every rejection is a typed reason the loop feeds
// back to the model, never something the driver has to guess about.

///|
const MAX_SHELL : Int32 = 8192

///|
const MAX_COMMANDS : Int32 = 8

///|
/// Longest single `stop_on` pattern; the host matches patterns against output, so a
/// pattern longer than an output line only wastes the model's tokens.
const MAX_STOP_ON : Int32 = 256

///|
/// Most `stop_on` patterns in one action; patterns are tried in list order.
const MAX_STOP_ON_PATTERNS : Int32 = 16

///|
/// Longest silence, in seconds, that `hang_s` may allow before the host kills a command.
const MAX_HANG_S : Int32 = 86400

///|
const MAX_SUMMARY : Int32 = 4096

///|
const TIMEOUT_DEFAULT : Int32 = 120

///|
const TIMEOUT_MIN : Int32 = 1

///|
const TIMEOUT_MAX : Int32 = 86400

///|
fn obj_field(j : Json, k : String) -> Json? {
  if j is Object(obj) {
    obj.get(k)
  } else {
    None
  }
}

///|
fn field_str(j : Json, k : String) -> String? {
  match obj_field(j, k) {
    Some(v) => if v is String(s) { Some(s) } else { None }
    None => None
  }
}

///|
fn field_int(j : Json, k : String) -> Int32? {
  match obj_field(j, k) {
    Some(v) => if v is Number(n, ..) { Some(n.to_int()) } else { None }
    None => None
  }
}

///|
fn field_bool(j : Json, k : String) -> Bool? {
  match obj_field(j, k) {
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
/// Whether a field is present with a non-null value. Used for fields an action does not
/// accept: a non-null value must be rejected, not silently dropped.
fn has_value(j : Json, k : String) -> Bool {
  match obj_field(j, k) {
    Some(Null) => false
    Some(_) => true
    None => false
  }
}

///|
/// Whether a field is present at all, including an explicit `null`. Watch fields on actions
/// without a watcher (batch/task/background/done) use this: writing `stop_on: null` or
/// `stream: false` there still means the model expected a watcher, so it is refused.
fn present(j : Json, k : String) -> Bool {
  match obj_field(j, k) {
    Some(_) => true
    None => false
  }
}

///|
/// Read `background`: true/false or absent (null counts as absent). A wrong type is rejected
/// rather than read as false, because the model asked for background work it will not get.
fn parse_background(j : Json) -> Result[Bool, String] {
  match field_bool(j, "background") {
    Some(flag) => Ok(flag)
    None =>
      match obj_field(j, "background") {
        None => Ok(false)
        Some(Null) => Ok(false)
        Some(_) =>
          Err(emit_error("bad-background", "background must be true or false"))
      }
  }
}

///|
/// Fields a task action never accepts: it is background work already, has no output
/// watcher, and takes no environment map. Rejecting them keeps a model from believing
/// they applied.
fn task_extra_error(env : Json) -> String? {
  if has_value(env, "background") {
    return Some(
      emit_error(
        "bad-background", "a task is background work already; background belongs on a foreground exec",
      ),
    )
  }
  if present(env, "stop_on") || present(env, "hang_s") || present(env, "stream") {
    return Some(
      emit_error(
        "bad-task-watch", "a task has no output watcher: stop_on, hang_s and stream apply only to a single foreground exec",
      ),
    )
  }
  if has_value(env, "env") {
    return Some(
      emit_error(
        "bad-env", "a task has no env field; set variables inline in the shell",
      ),
    )
  }
  None
}

///|
fn parse_json(s : String) -> Json? {
  Some(@json.parse(s)) catch {
    _ => None
  }
}

///|
/// One JSON object out of typed fields, so escaping stays the JSON library's job.
fn emit(fields : Map[String, Json]) -> String {
  Json::object(fields).stringify()
}

///|
fn emit_error(kind : String, detail : String) -> String {
  let m : Map[String, Json] = Map::Map([])
  m.set("v", Json::number(1.0))
  m.set("action", Json::string("retry"))
  m.set("reason", Json::string(kind + ": " + detail))
  emit(m)
}

///|
fn emit_done(summary : String) -> String {
  let m : Map[String, Json] = Map::Map([])
  m.set("v", Json::number(1.0))
  m.set("action", Json::string("done"))
  m.set("summary", Json::string(summary))
  emit(m)
}

///|
/// One command out of a batch action, canonicalised.
fn emit_command(shell : String, timeout_s : Int32, background : Bool) -> Json {
  let c : Map[String, Json] = Map::Map([])
  c.set("shell", Json::string(shell))
  c.set("timeout_s", Json::number(timeout_s.to_double()))
  if background {
    c.set("background", Json::boolean(true))
  }
  Json::object(c)
}

///|
/// Batch form for `execute-many`: several commands in one turn, run concurrently.
fn emit_exec_many(
  commands : Array[String],
  timeouts : Array[Int32],
  backgrounds : Array[Bool],
) -> String {
  let arr : Array[Json] = []
  for i in 0..<commands.length() {
    arr.push(emit_command(commands[i], timeouts[i], backgrounds[i]))
  }
  let m : Map[String, Json] = Map::Map([])
  m.set("v", Json::number(1.0))
  m.set("action", Json::string("exec"))
  m.set("commands", Json::array(arr))
  emit(m)
}

///|
/// Single-command exec in canonical form. `stop_on` is always a list when present (one
/// model string canonicalises to a one-element list), `hang_s` only when given, and
/// `stream` only when true; background work takes the task path instead.
fn emit_exec(
  shell : String,
  timeout_s : Int32,
  stop_on : Array[String],
  hang_s : Int32?,
  stream : Bool,
) -> String {
  let m : Map[String, Json] = Map::Map([])
  m.set("v", Json::number(1.0))
  m.set("action", Json::string("exec"))
  m.set("shell", Json::string(shell))
  m.set("timeout_s", Json::number(timeout_s.to_double()))
  if stop_on.length() > 0 {
    let patterns : Array[Json] = []
    for pattern in stop_on {
      patterns.push(Json::string(pattern))
    }
    m.set("stop_on", Json::array(patterns))
  }
  if hang_s is Some(seconds) {
    m.set("hang_s", Json::number(seconds.to_double()))
  }
  if stream {
    m.set("stream", Json::boolean(true))
  }
  emit(m)
}

///|
/// Canonical form of background work: a shell command or a sub-agent, behind one action.
fn emit_task(
  op : String,
  id : Int32?,
  kind : String?,
  spec : String?,
  timeout_s : Int32?,
  workdir : String?,
  harness : String?,
) -> String {
  let m : Map[String, Json] = Map::Map([])
  m.set("v", Json::number(1.0))
  m.set("action", Json::string("task"))
  m.set("op", Json::string(op))
  if id is Some(i) {
    m.set("id", Json::number(i.to_double()))
  }
  if kind is Some(k) {
    m.set("kind", Json::string(k))
  }
  if spec is Some(v) {
    m.set("spec", Json::string(v))
  }
  if timeout_s is Some(t) {
    m.set("timeout_s", Json::number(t.to_double()))
  }
  if workdir is Some(w) {
    m.set("workdir", Json::string(w))
  }
  if harness is Some(h) {
    m.set("harness", Json::string(h))
  }
  emit(m)
}

///|
fn clamp_timeout(raw : Int32?) -> Int32 {
  match raw {
    Some(t) =>
      if t < TIMEOUT_MIN {
        TIMEOUT_DEFAULT
      } else if t > TIMEOUT_MAX {
        TIMEOUT_MAX
      } else {
        t
      }
    None => TIMEOUT_DEFAULT
  }
}

///|
/// Read `stop_on` as one pattern or a bounded list of patterns. Blank patterns are
/// dropped, so an empty string, an empty list and a list of blanks all mean "absent".
fn parse_stop_on(env : Json) -> Result[Array[String], String] {
  match obj_field(env, "stop_on") {
    None => Ok([])
    Some(v) =>
      match v {
        String(s) =>
          if s.trim().length() == 0 {
            Ok([])
          } else if s.length() > MAX_STOP_ON {
            Err(
              emit_error(
                "stop-on-too-long",
                "stop_on is longer than \{MAX_STOP_ON} characters",
              ),
            )
          } else {
            Ok([s])
          }
        Array(list) => {
          let patterns : Array[String] = []
          for item in list {
            match item {
              String(s) =>
                if s.trim().length() > 0 {
                  if s.length() > MAX_STOP_ON {
                    return Err(
                      emit_error(
                        "stop-on-too-long",
                        "stop_on is longer than \{MAX_STOP_ON} characters",
                      ),
                    )
                  }
                  patterns.push(s)
                }
              _ =>
                return Err(
                  emit_error(
                    "bad-stop-on", "stop_on must be a string or a list of non-empty strings",
                  ),
                )
            }
          }
          if patterns.length() > MAX_STOP_ON_PATTERNS {
            Err(
              emit_error(
                "stop-on-too-many",
                "at most \{MAX_STOP_ON_PATTERNS} stop_on patterns, got \{patterns.length()}",
              ),
            )
          } else {
            Ok(patterns)
          }
        }
        _ =>
          Err(
            emit_error(
              "bad-stop-on", "stop_on must be a string or a list of non-empty strings",
            ),
          )
      }
  }
}

///|
/// Read `hang_s`: an integer number of seconds in 1..=86400, or absent. Unlike the
/// timeout, it has no silent default or clamp: a value the model got wrong is a typed
/// rejection it can correct.
fn parse_hang_s(env : Json) -> Result[Int32?, String] {
  let bad = fn() {
    emit_error(
      "bad-hang", "hang_s must be an integer between 1 and 86400 seconds",
    )
  }
  match obj_field(env, "hang_s") {
    None => Ok(None)
    Some(v) =>
      match v {
        Number(n, ..) => {
          let seconds = n.to_int()
          if n != seconds.to_double() || seconds < 1 || seconds > MAX_HANG_S {
            Err(bad())
          } else {
            Ok(Some(seconds))
          }
        }
        _ => Err(bad())
      }
  }
}

///|
/// Read `stream`: a boolean, default false. A non-boolean is rejected rather than read
/// as false, because the model meant something the loop cannot honour.
fn parse_stream(env : Json) -> Result[Bool, String] {
  match obj_field(env, "stream") {
    None => Ok(false)
    Some(v) =>
      if v is True {
        Ok(true)
      } else if v is False {
        Ok(false)
      } else {
        Err(emit_error("bad-stream", "stream must be true or false"))
      }
  }
}

///|
/// The first `stop_on` pattern, in list order, that is a literal substring of the text
/// seen so far. This is the guest-side rule for a streaming command: the pattern the
/// model listed first wins even when several appear.
pub fn first_matching_pattern(
  text : String,
  patterns : Array[String],
) -> String? {
  for pattern in patterns {
    if pattern.length() > 0 && text.contains(pattern) {
      return Some(pattern)
    }
  }
  None
}

///|
/// Validate a batch and canonicalise it, or reject the whole turn with a typed reason.
fn compile_batch(list : Array[Json]) -> String {
  let n = list.length()
  if n == 0 {
    return emit_error(
      "empty-batch", "commands was empty; use action done or one shell",
    )
  }
  if n > MAX_COMMANDS {
    return emit_error(
      "too-many-commands",
      "at most \{MAX_COMMANDS} commands per turn, got \{n}",
    )
  }
  let shells : Array[String] = []
  let timeouts : Array[Int32] = []
  let backgrounds : Array[Bool] = []
  for i in 0..<n {
    let c = list[i]
    if has_value(c, "workdir") {
      return emit_error(
        "bad-workdir",
        "command \{i} has no workdir field; cd inside its shell or use a task's workdir",
      )
    }
    if has_value(c, "env") {
      return emit_error(
        "bad-env",
        "command \{i} has no env field; set variables inline in its shell",
      )
    }
    if present(c, "stop_on") || present(c, "hang_s") || present(c, "stream") {
      return emit_error(
        "bad-batch-watch",
        "command \{i}: stop_on, hang_s and stream apply only to a single foreground exec",
      )
    }
    let background = match parse_background(c) {
      Ok(flag) => flag
      Err(error) => return error
    }
    let shell = match field_str(c, "shell") {
      Some(s) => s
      None => return emit_error("missing-shell", "command \{i} has no shell")
    }
    if shell.length() == 0 {
      return emit_error("empty-shell", "command \{i} had an empty shell")
    }
    if shell.length() > MAX_SHELL {
      return emit_error(
        "shell-too-long",
        "command \{i} is longer than \{MAX_SHELL} characters",
      )
    }
    shells.push(shell)
    timeouts.push(clamp_timeout(field_int(c, "timeout_s")))
    backgrounds.push(background)
  }
  if backgrounds.contains(true) && backgrounds.contains(false) {
    return emit_error(
      "bad-batch-mix", "a batch is either all background or all foreground; send two replies instead",
    )
  }
  emit_exec_many(shells, timeouts, backgrounds)
}

///|
/// Compile the model's envelope into the canonical action for this turn.
///
/// `ctx_tokens`/`ctx_limit` are part of the step contract the host calls with, but the
/// action compiler does not need them: the loop formats the status footer. The underscore
/// keeps the positional API while saying so.
pub fn step(
  turn : Int32,
  _ctx_tokens : Int32,
  _ctx_limit : Int32,
  reply : String,
) -> String {
  if turn <= 0 {
    return emit_error("bad-turn", "the turn number must be positive")
  }
  if reply.length() == 0 {
    return emit_error(
      "empty-reply", "reply with one JSON object as the protocol describes",
    )
  }
  let env = match parse_json(reply) {
    Some(j) => j
    None =>
      return emit_error(
        "not-json", "the reply was not a JSON object; reply with exactly one JSON object and no other text",
      )
  }
  let action = match field_str(env, "action") {
    Some(a) => a
    None => return emit_error("missing-action", "the reply had no action field")
  }
  if action == "done" {
    let summary = match field_str(env, "summary") {
      Some(s) => s
      None =>
        return emit_error(
          "missing-summary", "a done reply needs a summary field",
        )
    }
    if summary.length() == 0 {
      return emit_error(
        "empty-summary", "a done reply needs a non-empty summary",
      )
    }
    if summary.length() > MAX_SUMMARY {
      return emit_error(
        "summary-too-long",
        "the summary is longer than \{MAX_SUMMARY} characters",
      )
    }
    if has_value(env, "workdir") {
      return emit_error("bad-workdir", "done has no workdir field")
    }
    if has_value(env, "env") {
      return emit_error("bad-env", "done has no env field")
    }
    if has_value(env, "background") {
      return emit_error(
        "bad-background", "done is not work; drop the background field",
      )
    }
    if present(env, "stop_on") ||
      present(env, "hang_s") ||
      present(env, "stream") {
      return emit_error(
        "bad-watch", "done has no output watcher; stop_on, hang_s and stream belong on an exec",
      )
    }
    return emit_done(summary)
  }
  // Background work: one action, two kinds. `job` and `subagent` are the old names and stay
  // accepted so nothing written against them breaks; the canonical form is `task`.
  if action == "task" || action == "job" || action == "subagent" {
    let op = match field_str(env, "op") {
      Some(o) => o
      None => return emit_error("missing-op", "a task reply needs an op field")
    }
    match task_extra_error(env) {
      Some(error) => return error
      None => ()
    }
    if op != "spawn" && has_value(env, "workdir") {
      return emit_error(
        "bad-workdir",
        "workdir belongs on a task spawn, not on op " + op,
      )
    }
    // `job` only ever meant a shell command; `subagent` only ever meant an agent.
    let default_kind = if action == "subagent" { "agent" } else { "shell" }
    if op == "all" {
      return emit_task("all", None, None, None, None, None, None)
    }
    if op == "spawn" {
      let kind = match field_str(env, "kind") {
        Some(k) => k
        None => default_kind
      }
      if kind != "shell" && kind != "agent" {
        return emit_error(
          "bad-kind",
          "kind must be shell or agent, got: " + kind,
        )
      }
      // The old names called the payload `shell` (job) or `task` (subagent).
      let spec = match field_str(env, "spec") {
        Some(v) => v
        None =>
          match field_str(env, if kind == "agent" { "task" } else { "shell" }) {
            Some(v) => v
            None =>
              return emit_error(
                "missing-spec", "a spawn needs the command (shell) or the task text (agent)",
              )
          }
      }
      if spec.length() == 0 {
        return emit_error("empty-spec", "the task payload was empty")
      }
      if spec.length() > MAX_SHELL {
        return emit_error("spec-too-long", "the task payload is too long")
      }
      let workdir = match obj_field(env, "workdir") {
        None => None
        Some(v) =>
          match v {
            Null => None
            String(w) =>
              if w.length() > MAX_SHELL {
                return emit_error(
                  "workdir-too-long", "the workdir path is too long",
                )
              } else if w.length() == 0 {
                None
              } else {
                Some(w)
              }
            _ =>
              return emit_error("bad-workdir", "workdir must be a string path")
          }
      }
      let timeout = if kind == "shell" {
        Some(clamp_timeout(field_int(env, "timeout_s")))
      } else {
        None
      }
      // The harness is carried through untouched; whether it is required (agent) or refused
      // (shell) is a semantic check the guest makes, where the offered set is known.
      let harness = match field_str(env, "harness") {
        Some(h) => if h.length() == 0 { None } else { Some(h) }
        None => None
      }
      return emit_task(
        "spawn",
        None,
        Some(kind),
        Some(spec),
        timeout,
        workdir,
        harness,
      )
    }
    if op == "poll" || op == "wait" || op == "cancel" {
      let id = match field_int(env, "id") {
        Some(i) => i
        None =>
          return emit_error(
            "missing-task-id", "a task reply needs an integer id",
          )
      }
      if id < 0 {
        return emit_error("bad-task-id", "the task id must not be negative")
      }
      let timeout = if op == "wait" {
        Some(clamp_timeout(field_int(env, "timeout_s")))
      } else {
        None
      }
      return emit_task(op, Some(id), None, None, timeout, None, None)
    }
    return emit_error(
      "bad-op",
      "task op must be spawn, poll, wait, cancel or all, got: " + op,
    )
  }
  if action != "exec" {
    return emit_error(
      "unknown-action",
      "action must be exec, job, subagent or done, got: " + action,
    )
  }
  // exec has no per-command workdir/env: the shell can `cd` or set variables inline, and a
  // task has a workdir. Reject the fields instead of silently ignoring them (this also covers
  // the top level of a batch).
  if has_value(env, "workdir") {
    return emit_error(
      "bad-workdir", "exec has no workdir field; cd inside the shell or use a task's workdir",
    )
  }
  if has_value(env, "env") {
    return emit_error(
      "bad-env", "exec has no env field; set variables inline in the shell",
    )
  }
  // Batch form: several independent commands in one turn, run concurrently by the host.
  match obj_field(env, "commands") {
    Some(v) =>
      return match v {
        Array(list) => {
          if present(env, "stop_on") ||
            present(env, "hang_s") ||
            present(env, "stream") {
            return emit_error(
              "bad-batch-watch", "a batch has no output watcher: stop_on, hang_s and stream apply only to a single foreground exec",
            )
          }
          if has_value(env, "background") {
            return emit_error(
              "bad-batch-background", "put background on each command in the batch, not on the batch itself",
            )
          }
          compile_batch(list)
        }
        _ =>
          emit_error(
            "bad-commands", "commands must be a list of {shell, timeout_s} objects",
          )
      }
    None => ()
  }
  let shell = match field_str(env, "shell") {
    Some(s) => s
    None =>
      return emit_error("missing-shell", "an exec reply needs a shell field")
  }
  if shell.length() == 0 {
    return emit_error("empty-shell", "the shell command was empty")
  }
  if shell.length() > MAX_SHELL {
    return emit_error(
      "shell-too-long",
      "the shell command is longer than \{MAX_SHELL} characters",
    )
  }
  // stop_on/hang_s/stream are typed even when `background` is true: a field the model got
  // wrong is rejected so it can fix its reply, rather than silently ignored.
  let stop_on = match parse_stop_on(env) {
    Ok(patterns) => patterns
    Err(error) => return error
  }
  let hang_s = match parse_hang_s(env) {
    Ok(seconds) => seconds
    Err(error) => return error
  }
  let stream = match parse_stream(env) {
    Ok(flag) => flag
    Err(error) => return error
  }
  // `background: true` on a single exec is sugar for a shell task; the guest only ever sees
  // the one canonical action. A task has no output watcher, so asking for stop_on/hang_s or
  // stream together with background would silently drop those fields; reject the reply and
  // say why instead of pretending they apply.
  let background = match parse_background(env) {
    Ok(flag) => flag
    Err(error) => return error
  }
  if background {
    if present(env, "stop_on") ||
      present(env, "hang_s") ||
      present(env, "stream") {
      return emit_error(
        "bad-background", "background work is a plain shell task: stop_on, hang_s and stream apply only to foreground exec; send two replies or use a foreground command",
      )
    }
    return emit_task(
      "spawn",
      None,
      Some("shell"),
      Some(shell),
      Some(clamp_timeout(field_int(env, "timeout_s"))),
      None,
      None,
    )
  }
  emit_exec(
    shell,
    clamp_timeout(field_int(env, "timeout_s")),
    stop_on,
    hang_s,
    stream,
  )
}

///|
pub fn version_line() -> String {
  "limes-kernel 0.21.2 (component model, wasi-preview2)"
}
