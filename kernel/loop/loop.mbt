// The loop: one implementation, two entry packages (see kernel/agent and
// kernel/harnesses/plan). A profile is the only thing that differs between them, and it is
// policy the operator loaded, not policy the host imposes.
//
// The agent brain: the loop lives here, in the guest.
//
// Freehand's rule survives intact — the model decides strategy, time and memory. What
// changed is who holds the loop: the guest does, and the host supplies only the
// capabilities a component cannot have (a process, the model connection, the disk).
// Every capability is a typed import, so the boundary is checked by the toolchain.

///|
/// What makes one harness different from another: the words it adds to the model-facing
/// description, and whether it asks the model to re-state its plan on a cadence.
///
/// Both are deliberately small. A harness that rewrote the protocol or quietly changed the
/// budget would not be a different loop but a different runtime.
pub(all) struct Profile {
  name : String
  /// Appended to the standard capability notice, after a blank line.
  prompt_suffix : String
  /// Every N turns, add one line asking the model to say where it is. 0 = never.
  checkpoint_every : Int32
}

///|
fn persist(msgs : Array[Json]) -> Result[Unit, String] {
  @memory.write(@protocol.messages_json(msgs))
}

///|
/// Lines a person wrote while the run was going. The guest is single-threaded and the
/// background coroutine only appends (never awaits mid-write), so a plain array is safe.
let human_queue : Array[String] = []

///|
/// Move anything the human said into the transcript. Returns how many messages arrived.
fn drain_human(msgs : Array[Json]) -> Int32 {
  let mut taken = 0
  while human_queue.length() > 0 {
    let line = human_queue.remove(0)
    msgs.push(@protocol.message("user", "[human] " + line))
    taken = taken + 1
  }
  taken
}

///|
/// Adopt what is on disk, if it is usable. A cleared transcript is honoured, but the
/// runtime description goes back in: without it the model no longer knows how this
/// harness works, which is a worse outcome than "clearing did not fully clear".
fn adopt(current : Array[Json], profile : Profile) -> (Array[Json], Bool) {
  match @protocol.parse_messages_opt(@memory.read()) {
    None => (current, false)
    Some(a) =>
      if a.length() == 0 {
        let fresh : Array[Json] = []
        fresh.push(@protocol.message("system", system_prompt(profile)))
        (fresh, true)
      } else {
        (a, false)
      }
  }
}

///|
/// The model-facing description for this harness: the shared capability notice plus this
/// profile's own words, so a loaded loop always describes what it actually does.
pub fn system_prompt(profile : Profile) -> String {
  let base = @protocol.system_prompt(
    @state.settings().subagents,
    harness_pairs(@state.settings().harnesses),
  )
  if profile.prompt_suffix.length() == 0 {
    base
  } else {
    base + "\n\n" + profile.prompt_suffix
  }
}

///|
/// The whole agent: replay the transcript from memory, then loop until the task is done.
pub async fn run(
  task : String,
  _background_group : @async-core.TaskGroup[Unit],
  profile : Profile,
) -> Result[String, String] {
  let cfg = @state.settings()
  let max_turns = cfg.max_turns.reinterpret_as_int()
  let ctx_limit = cfg.context_limit.reinterpret_as_int()
  let max_cost_micros = cfg.max_cost_micros.reinterpret_as_int64()
  let mut msgs = @protocol.parse_messages(@memory.read())
  if msgs.length() == 0 {
    msgs.push(@protocol.message("system", system_prompt(profile)))
  }
  msgs.push(@protocol.message("user", task))

  match persist(msgs) {
    Ok(_) => ()
    Err(e) => return Err("could not persist the transcript: " + e)
  }

  // One coroutine parks on the host waiting for the human; the loop below only reads the
  // queue. This is what the async ABI is for here: waiting costs no thread and no guest time.
  _background_group.spawn_bg(async fn() {
    while true {
      match @control.recv(2) {
        Some(line) => human_queue.push(line)
        None => ()
      }
    }
  })

  let mut turn = 0
  // Provider context-overflow: the memory file stays exactly as the model left it. The next
  // request is built from a bounded view (system + most recent messages) and carries a
  // factual note; the model can edit its transcript if it wants future calls smaller. If the
  // bounded view also overflows, the run fails with the typed error instead of deleting
  // memory to make the call fit.
  let mut overflow_view = false
  while turn < max_turns {
    turn = turn + 1
    // The transcript is the source of truth, not this variable: the model may have edited
    // the file with a shell command, and those edits must be what it sees next turn.
    let (adopted, cleared) = adopt(msgs, profile)
    msgs = adopted
    let arrived = drain_human(msgs)
    let mut cleared_note = ""
    if cleared {
      cleared_note = "[harness] your transcript was empty, so the runtime description was re-added at the top.\n"
    }
    // A human line taken from the queue is only in memory, and the transcript is re-read as
    // soon as the model answers (so a background edit is not overwritten). Write what we are
    // about to send before the call, or that re-read would drop the line.
    if arrived > 0 {
      match persist(msgs) {
        Ok(_) => ()
        Err(e) => return Err("could not persist the transcript: " + e)
      }
    }
    let payload = if overflow_view {
      @protocol.messages_json(@protocol.trim(msgs, 8))
    } else {
      @protocol.messages_json(msgs)
    }
    let completed = @llm.complete(payload)
    // The call can take a long time, and a background shell task can edit the transcript
    // while it is in flight. Re-read the file here, before anything the rest of this turn
    // persists: the file wins over this turn's in-memory copy, and the reply just received
    // (which the file cannot know yet) is appended to what was re-read, not written over it.
    let (after_llm, cleared_by_llm) = adopt(msgs, profile)
    msgs = after_llm
    if cleared_by_llm {
      cleared_note = "[harness] your transcript was empty, so the runtime description was re-added at the top.\n"
    }
    let reply = match completed {
      Ok(r) => {
        overflow_view = false
        r
      }
      Err(e) =>
        if e.has_prefix("truncated:") || e.has_prefix("tool-call:") {
          // The model's answer was unusable, but that is information it can act on.
          msgs.push(@protocol.message("user", cleared_note + "[harness] " + e))
          match persist(msgs) {
            Ok(_) => ()
            Err(err) => return Err("could not persist the transcript: " + err)
          }
          continue
        } else if e.has_prefix("context-overflow:") && !overflow_view {
          // The request was too large. Keep every message in the transcript (the model owns
          // its memory) and let the next request omit the oldest messages from the request
          // only; the note is a fact the model can act on.
          overflow_view = true
          msgs.push(
            @protocol.message(
              "user",
              cleared_note +
              "[harness] the request was too large for this model; the oldest messages were omitted from this request only. Your transcript file is unchanged and is yours to edit.",
            ),
          )
          match persist(msgs) {
            Ok(_) => ()
            Err(err) => return Err("could not persist the transcript: " + err)
          }
          continue
        } else {
          return Err("the model call failed: " + e)
        }
    }
    // The meter is the host's accounting of what this run has really spent. The guest
    // reads it and decides; the host never tells it what to do about the number.
    let spent = @state.usage()
    if max_cost_micros > 0 &&
      spent.cost_micros.reinterpret_as_int64() >= max_cost_micros {
      return Err(
        "stopped: spend reached the budget (" +
        spent.cost_micros.to_string() +
        " micros)",
      )
    }
    // The window is measured against what we just sent, not against everything this
    // session has ever sent: summing the calls would inflate the reading every turn and
    // make the model prune a context that is still small.
    let ctx_tokens = if spent.last_input_tokens.to_int() > 0 {
      spent.last_input_tokens.to_int()
    } else {
      payload.length() / 4
    }
    let compiled = @protocol.step(turn, ctx_tokens, ctx_limit, reply)
    let parsed_action = @json.parse(compiled) catch {
      _ => return Err("the kernel returned an action that is not JSON")
    }
    let action = parsed_action
    let kind = match @protocol.string_field(action, "action") {
      Some(k) => k
      None => return Err("the kernel returned an action with no kind")
    }
    if kind == "done" {
      let summary = match @protocol.string_field(action, "summary") {
        Some(s) => s
        None => ""
      }
      // A human message that arrived during this last turn would otherwise be dropped by
      // the exit: it is persisted either way, and answered with one more turn when the
      // budget has one left.
      let answered = drain_human(msgs) > 0
      match persist(msgs) {
        Ok(_) => ()
        Err(e) => return Err("could not persist the transcript: " + e)
      }
      if answered && turn < max_turns {
        continue
      }
      // No turn is left to answer it: the message is on disk for the next run, and the
      // summary the model already produced is this run's answer — not an error that loses it.
      return Ok(summary)
    }
    // Everything the harness has to say about this turn is collected first, then appended
    // after the transcript has been re-read: the model may have edited the file with a
    // shell command, and its edit must not be overwritten by our in-memory copy.
    let mut note = ""
    if kind == "task" {
      msgs.push(@protocol.message("assistant", reply))
      let op = match @protocol.string_field(action, "op") {
        Some(o) => o
        None => ""
      }
      note = if op == "all" {
        let items = @work.all()
        if items.length() == 0 {
          "[harness] no background tasks in this session"
        } else {
          let mut text = ""
          for item in items {
            let base = "#" +
              item.id.to_string() +
              " " +
              task_state_text(item.state)
            // A finished shell task's state line already names its log path; adding "at"
            // would print the same path twice. Running/cancelled/failed tasks and agent
            // summaries still get the location.
            let line = match item.state {
              Done(result) =>
                match result.exit_code {
                  Some(_) => base
                  None => base + " at " + task_at_text(item.at)
                }
              _ => base + " at " + task_at_text(item.at)
            }
            text = text + line + "\n"
          }
          text
        }
      } else if op == "spawn" {
        let kind_text = match @protocol.string_field(action, "kind") {
          Some(k) => k
          None => "shell"
        }
        // A sub-agent is a second model loop. When this run does not allow them, refuse here
        // rather than relying on the host, and never leak the switch's name to the model.
        if kind_text == "agent" && !@state.settings().subagents {
          "[harness] sub-agents are not available in this session"
        } else if kind_text == "agent" || kind_text == "shell" {
          spawn_task(action, kind_text)
        } else {
          "[harness] task kind must be shell or agent, got: " + kind_text
        }
      } else {
        let id = match @protocol.int_field(action, "id") {
          Some(i) => i
          None => -1
        }
        if id < 0 {
          "[harness] a task reply needs an integer id"
        } else if op == "wait" {
          let timeout_s = match @protocol.int_field(action, "timeout_s") {
            Some(t) => t
            None => 120
          }
          match
            @work.wait(
              id.reinterpret_as_uint(),
              timeout_s.reinterpret_as_uint(),
            ) {
            Ok(state) => "task " + id.to_string() + " " + task_state_text(state)
            Err(e) => "[harness] " + e
          }
        } else if op == "poll" {
          match @work.poll(id.reinterpret_as_uint()) {
            Ok(state) => "task " + id.to_string() + " " + task_state_text(state)
            Err(e) => "[harness] " + e
          }
        } else if op == "cancel" {
          match @work.cancel(id.reinterpret_as_uint()) {
            Ok(state) => "task " + id.to_string() + " " + task_state_text(state)
            Err(e) => "[harness] " + e
          }
        } else {
          "[harness] unknown task op"
        }
      }
    } else if kind == "exec" {
      // The transcript was re-read right after the model call, so this write keeps any edit a
      // background task made meanwhile and adds only the reply the file could not have.
      msgs.push(@protocol.message("assistant", reply))
      match persist(msgs) {
        Ok(_) => ()
        Err(e) => return Err("could not persist the transcript: " + e)
      }
      // Batch form: run them together and put every result in one turn.
      let batch = @protocol.field(action, "commands")
      if batch is Some(v) {
        match v {
          Array(list) => {
            let commands : Array[@work.Command] = []
            let backgrounds : Array[Bool] = []
            let shells : Array[String] = []
            for item in list {
              let shell = match @protocol.string_field(item, "shell") {
                Some(x) => x
                None => ""
              }
              let timeout_s = match @protocol.int_field(item, "timeout_s") {
                Some(t) => t
                None => 120
              }
              commands.push({
                shell,
                timeout_s: timeout_s.reinterpret_as_uint(),
              })
              shells.push(shell)
              backgrounds.push(
                @protocol.bool_field(item, "background") == Some(true),
              )
            }
            let any_bg = backgrounds.contains(true)
            let any_fg = backgrounds.contains(false)
            if any_bg && any_fg {
              note = "[harness] a batch is either all background or all foreground; mixed batches are rejected"
            } else if any_bg {
              // Every command becomes its own shell task; the turn ends with the handles.
              for i in 0..<commands.length() {
                let started = match
                  @work.spawn(
                    @work.TaskKind::Shell,
                    commands[i].shell,
                    Some(commands[i].timeout_s),
                    None,
                    None,
                  ) {
                  Ok(task) =>
                    "[task " +
                    task.id.to_string() +
                    "] at " +
                    task_at_text(task.at)
                  Err(e) => "[harness] could not start the task: " + e
                }
                note = note + "$ " + shells[i] + " &\n" + started + "\n"
              }
            } else {
              let results = @work.execute_many(commands)
              for i in 0..<results.length() {
                let body = match results[i] {
                  Ok(res) =>
                    res.output + "\n[exit " + res.exit_code.to_string() + "]"
                  Err(e) => "[harness] this command could not run: " + e
                }
                note = note + "$ " + commands[i].shell + "\n" + body + "\n"
              }
            }
          }
          _ =>
            note = "[harness] malformed batch: commands must be a list of command objects"
        }
      } else {
        let shell = match @protocol.string_field(action, "shell") {
          Some(s) => s
          None => return Err("the kernel returned an exec action with no shell")
        }
        let timeout_s = match @protocol.int_field(action, "timeout_s") {
          Some(t) => t
          None => 120
        }
        let stop_on : Array[String] = match @protocol.field(action, "stop_on") {
          Some(Array(list)) => {
            let patterns : Array[String] = []
            for item in list {
              if item is String(s) {
                patterns.push(s)
              }
            }
            patterns
          }
          _ => []
        }
        let hang_s = match @protocol.int_field(action, "hang_s") {
          Some(seconds) => Some(seconds.reinterpret_as_uint())
          None => None
        }
        let stream = @protocol.bool_field(action, "stream") == Some(true)
        note = if stream {
          // The guest reads the chunks as they arrive and drops the stream itself on the
          // first matching pattern; the host kills the command group when the reader lets go.
          run_stream(shell, timeout_s.reinterpret_as_uint(), stop_on, hang_s)
        } else if stop_on.length() > 0 || hang_s is Some(_) {
          match
            @work.execute_until(
              shell,
              timeout_s.reinterpret_as_uint(),
              stop_on,
              hang_s,
            ) {
            Ok(res) => res.output + "\n[exit " + res.exit_code.to_string() + "]"
            Err(e) => "[harness] the command could not run: " + e
          }
        } else {
          match @work.execute(shell, timeout_s.reinterpret_as_uint()) {
            Ok(res) => res.output + "\n[exit " + res.exit_code.to_string() + "]"
            Err(e) => "[harness] the command could not run: " + e
          }
        }
      }
    } else {
      let reason = match @protocol.string_field(action, "reason") {
        Some(r) => r
        None => "rejected"
      }
      note = "[harness] the step was rejected — " + reason
    }
    // Pick up whatever the model changed while its command ran; the file wins.
    let (edited, cleared_after) = adopt(msgs, profile)
    msgs = edited
    if cleared_after {
      cleared_note = "[harness] your transcript was empty, so the runtime description was re-added at the top.\n"
    }
    // One observation, carrying the status footer the prompt promises.
    let spent_now = @state.usage()
    let footer = status_line(turn, msgs, ctx_tokens, ctx_limit, spent_now)
    let mut checkpoint = ""
    if profile.checkpoint_every > 0 && turn % profile.checkpoint_every == 0 {
      checkpoint = "\n[" +
        profile.name +
        "] checkpoint: say which step you are on and what the next one is, if that is still useful.\n"
    }
    msgs.push(
      @protocol.message(
        "user",
        cleared_note + note + "\n" + footer + checkpoint,
      ),
    )
    match persist(msgs) {
      Ok(_) => ()
      Err(e) => return Err("could not persist the transcript: " + e)
    }
  }
  Err("stopped after " + max_turns.to_string() + " turns without finishing")
}

///|
/// Run one streaming command and build the observation text for the model.
///
/// The guest is the reader: it accumulates chunks as they arrive and drops the stream the
/// moment `stop_on` matches (the host then kills the command's process group), so policy
/// lives here and the model still receives the whole result at the end of the turn.
async fn run_stream(
  shell : String,
  timeout_s : UInt32,
  stop_on : Array[String],
  hang_s : UInt32?,
) -> String {
  let stream = match @work.execute_stream(shell, timeout_s, hang_s) {
    Ok(s) => s
    Err(e) => return "[harness] the command could not run: " + e
  }
  let mut out = ""
  let mut note = ""
  let mut done = false
  let mut dropped = false
  while !done {
    match stream.read(1) {
      // `Some([])` is no progress yet, not the end: keep waiting for the next event.
      Some([]) => ()
      Some(events) =>
        for i in 0..<events.length() {
          if !done {
            let event = events[i]
            match event {
              Chunk(text) => {
                out = out + text
                match @protocol.first_matching_pattern(out, stop_on) {
                  Some(pattern) => {
                    done = true
                    // Dropping the reader is the signal the host turns into a kill of the
                    // command's process group.
                    stream.drop()
                    dropped = true
                    note = out +
                      "\n[stopped early: output matched \"" +
                      pattern +
                      "\"]\n[exit 124]"
                  }
                  None => ()
                }
              }
              Finished(res) => {
                done = true
                note = res.output + "\n[exit " + res.exit_code.to_string() + "]"
              }
              Failed(msg) => {
                done = true
                note = "[harness] the command could not run: " + msg
              }
            }
          }
        }
      None => {
        done = true
        note = out + "\n[harness] the command stream ended without a result"
      }
    }
  }
  // Every path that did not already drop (normal terminal event, early close) releases the
  // stream too; the generated close is idempotent, so this is safe on the early-stop path.
  if !dropped {
    stream.drop()
  }
  note
}

///|
/// The one-line status footer: what the model has spent and where it stands.
///
/// Freehand's A3 gives the model a meter instead of rules; a meter the model cannot read is
/// not a meter. This line is appended to every observation.
fn status_line(
  turn : Int32,
  msgs : Array[Json],
  ctx_tokens : Int32,
  ctx_limit : Int32,
  usage : @state.UsageSnapshot,
) -> String {
  let in_tokens = usage.input_tokens.to_int()
  let out_tokens = usage.output_tokens.to_int()
  let cost = usage.cost_micros.reinterpret_as_int64().to_double() / 1000000.0
  let cost_text = if cost >= 0.01 { cost.to_string() } else { "\{cost}" }
  let mut line = "[turn " + turn.to_string()
  line = line + " | " + msgs.length().to_string() + " msgs"
  line = line +
    " | ctx " +
    @protocol.human_tokens(ctx_tokens) +
    "/" +
    @protocol.human_tokens(ctx_limit)
  line = line +
    " | " +
    @protocol.human_tokens(in_tokens) +
    " in / " +
    @protocol.human_tokens(out_tokens) +
    " out"
  line = line + " | $" + cost_text
  line = line +
    " | " +
    @protocol.human_duration(usage.elapsed_ms.reinterpret_as_int64()) +
    "]"
  line
}

///|
/// A task's `at` in the form a shell command can read. The host returns paths relative to
/// the session directory (`log/tasks/<id>.out`); the model's command runs in the work
/// directory, so it needs `$LIMES_SESSION_DIR/` in front. Remote providers may return an
/// absolute path or URL, which stays as given.
fn task_at_text(at : String) -> String {
  if at.has_prefix("/") || at.has_prefix("http://") || at.has_prefix("https://") {
    at
  } else {
    "$LIMES_SESSION_DIR/" + at
  }
}

///|
/// One line a model can read: what happened to a task handle.
fn task_state_text(state : @work.TaskState) -> String {
  match state {
    Running => "running"
    Done(result) =>
      match result.exit_code {
        Some(code) =>
          "exited with code " +
          code.to_string() +
          "; log " +
          task_at_text(result.output)
        None => "finished: " + result.output
      }
    Cancelled => "cancelled"
    Failed(reason) => "failed: " + reason
  }
}

///|
/// Start background work from a task reply, and return the line the model reads.
async fn spawn_task(action : Json, kind_text : String) -> String {
  let spec = match @protocol.string_field(action, "spec") {
    Some(v) => v
    None => ""
  }
  let timeout_s = match @protocol.int_field(action, "timeout_s") {
    Some(t) => Some(t.reinterpret_as_uint())
    None => None
  }
  let workdir = match @protocol.string_field(action, "workdir") {
    Some(w) => Some(w)
    None => None
  }
  let harness = match @protocol.string_field(action, "harness") {
    Some(h) => if h.length() == 0 { None } else { Some(h) }
    None => None
  }
  // A shell task has no loop of its own; an agent task has to name one this run offers.
  let offered = @state.settings().harnesses
  if kind_text == "shell" && harness is Some(_) {
    return "[harness] a shell task has no harness field"
  }
  if kind_text == "agent" {
    match harness {
      Some(name) => {
        let mut known = false
        for h in offered {
          if h.name == name {
            known = true
          }
        }
        if !known {
          return "[harness] unknown harness \"" +
            name +
            "\"; this run offers: " +
            harness_names(offered)
        }
      }
      None => return "[harness] an agent task needs a \"harness\""
    }
  }
  match
    @work.spawn(task_kind_of(kind_text), spec, timeout_s, workdir, harness) {
    Ok(task) =>
      "[task " +
      task.id.to_string() +
      "] " +
      task_state_text(task.state) +
      "; at " +
      task_at_text(task.at)
    Err(e) => "[harness] could not start the task: " + e
  }
}

///|
/// The (name, hint) pairs the prompt renders; keeps the prompt library free of the
/// interface package.
fn harness_pairs(offered : Array[@state.Harness]) -> Array[(String, String)] {
  let names : Array[String] = []
  let hints : Array[String] = []
  for h in offered {
    names.push(h.name)
    hints.push(h.hint)
  }
  @protocol.harness_pairs(names, hints)
}

///|
/// The offered harness names, comma-joined for the message that lists them.
fn harness_names(offered : Array[@state.Harness]) -> String {
  let names : Array[String] = []
  for h in offered {
    names.push(h.name)
  }
  @protocol.harness_names(names)
}

///|
fn task_kind_of(text : String) -> @work.TaskKind {
  if text == "agent" {
    @work.TaskKind::Agent
  } else {
    @work.TaskKind::Shell
  }
}

///|
pub fn version_line() -> String {
  @protocol.version_line()
}
