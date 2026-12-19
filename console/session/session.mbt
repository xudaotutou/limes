///|
/// The shared reader for a Limes session directory: open a session, read what it holds,
/// list its siblings, and send the two things a person is allowed to send from outside
/// (an inbox line and a stop request).
///
/// Two rules hold everywhere here:
///
/// - **Reading never panics.** A torn or missing file is an absence, not a crash: a live
///   session is being written to while this runs.
/// - **Writing is append or signal.** `Session::send_human` appends to the human inbox and
///   `Session::request_stop` sends SIGUSR1 to the host named by `host.pid` (there is no
///   stop file: a command that can write files must not be able to forge the person's
///   brake). Nothing here ever rewrites the transcript: that file is the model's own
///   memory.
///
/// What it does *not* do: launch sessions, hold locks on a session, or decide anything
/// from what it reads. The transcript and `meta.json` are untrusted, model-influenced
/// data; treating them as evidence is the console's decision to get wrong, not this
/// package's job to make.

///|
/// The subdirectory of a session that holds the model's memory.
///
/// The same name the host uses (`MEMORY_DIR` in `crates/host/src/agent_host.rs`). It is
/// the unit a deployment mounts into the sandbox: `session_memory:/state/sessions/<id>/memory`
/// on Compose, a `memory` volume on both Pods on K3s (ADR 0009 §5).
pub const MEMORY_DIR : String = "memory"

///|
/// The subdirectory of a session that holds the human's write surface.
pub const HUMAN_DIR : String = "human"

///|
/// The file a running host publishes its pid to, so a person's brake can reach it.
///
/// The same name the host uses (`HOST_PID_FILE` in `crates/host/src/agent_host.rs`).
/// There is no stop *file* any more: a model's command can write anywhere in its session
/// directory, so a writable `stop` file let the command forge the person's brake. A pid
/// file it can read is not a brake it can pull — `request_stop` sends a signal, not a
/// file write.
pub const HOST_PID_FILE : String = "host.pid"

///|
/// The environment variable that names the user's home directory: `HOME` on Unix,
/// `USERPROFILE` on Windows (the same split as the Rust reader).
#cfg(platform="windows")
fn home_env_var() -> String {
  "USERPROFILE"
}

///|
#cfg(not(platform="windows"))
fn home_env_var() -> String {
  "HOME"
}

///|
/// The user's home directory, or None when the variable is unset or empty.
fn user_home_dir() -> String? {
  match @env.get_env_var(home_env_var()) {
    Some(home) => if home.is_empty() { None } else { Some(home) }
    None => None
  }
}

///|
/// `~/.limes` (`%USERPROFILE%\.limes` on Windows), ignoring `LIMES_HOME`.
///
/// This is the fallback the console and the host share when neither a fixture nor an
/// explicit `LIMES_HOME` names another directory. The relative `.limes` is the last
/// resort, used only when the home variable is unset or empty.
pub fn default_home_base() -> String {
  match user_home_dir() {
    Some(home) => join_path(home, ".limes")
    None => ".limes"
  }
}

///|
/// `$LIMES_HOME`, defaulting to `~/.limes` (`%USERPROFILE%\.limes` on Windows), else
/// the relative `.limes` when no home variable is set — the same rule the host, the
/// console and the CLI use.
///
/// An empty `LIMES_HOME` is treated as unset, like Rust's
/// `limes_session::default_home`; values are otherwise used verbatim. (The console's
/// config layer trims its own variables, matching `crates/console`.)
pub fn default_home() -> String {
  match @env.get_env_var("LIMES_HOME") {
    Some(home) => if home.is_empty() { default_home_base() } else { home }
    None => default_home_base()
  }
}

// ---------------------------------------------------------------------------------------
// Native helpers (see native.c): liveness of the host pid, SIGUSR1, flock on .lock.
// ---------------------------------------------------------------------------------------

///|
extern "C" fn host_is_live_ffi(pid : Int32) -> Int32 = "limes_session_host_is_live"

///|
extern "C" fn send_sigusr1_ffi(pid : Int32) -> Int32 = "limes_session_send_sigusr1"

///|
extern "C" fn strerror_ffi(err : Int32) -> Bytes = "limes_session_strerror"

///|
#borrow(path)
extern "C" fn lock_is_held_ffi(path : Bytes) -> Int32 = "limes_session_lock_is_held"

///|
/// Send SIGUSR1 to `pid`; returns 0 on success or the errno on failure.
fn send_sigusr1(pid : Int32) -> Int32 {
  send_sigusr1_ffi(pid)
}

///|
/// Is `pid` alive and still the limes process that published it?
fn host_is_live(pid : Int32) -> Bool {
  host_is_live_ffi(pid) != 0
}

///|
fn os_error_text(err : Int32) -> String {
  @utf8.decode_lossy(strerror_ffi(err))
}

///|
/// Read a text file for `request_stop`, keeping the Rust `fs::read_to_string` error
/// text as the inner cause (anyhow's `.with_context` displays it after ": "). An
/// unreadable path reports `<strerror> (os error <errno>)`; invalid UTF-8 reports
/// `stream did not contain valid UTF-8` — exactly what `std::io::Error` displays.
fn read_text_for_stop(path : String) -> Result[String, String] {
  let bytes = @fs.read_file(path) catch {
    @os_error.OsError(_, raw_code~, ..) =>
      return Err(
        os_error_text(raw_code) + " (os error " + raw_code.to_string() + ")",
      )
    error => return Err(@debug.to_string(error))
  }
  let text = @utf8.decode(bytes) catch {
    _ => return Err("stream did not contain valid UTF-8")
  }
  Ok(text)
}

// ---------------------------------------------------------------------------------------
// Human inbox resolution and append.
// ---------------------------------------------------------------------------------------

///|
/// Resolve the human inbox the way the host does (`session_inbox` in
/// `host/src/agent_host.rs`):
///
/// - `LIMES_HUMAN_DIR`, when set, replaces the location outright — absolute as-is, a
///   relative path joined onto the session directory.
/// - Otherwise it is `<session>/human/inbox.jsonl`.
///
/// The legacy `<session>/inbox.jsonl` is deliberately not written: the host switches to
/// the new location the moment this file exists, and P0-2 made the new location the one
/// owner.
pub fn human_inbox_path(session_dir : String) -> String {
  match @env.get_env_var("LIMES_HUMAN_DIR") {
    Some(dir) => {
      let base = if path_is_absolute(dir) {
        dir
      } else {
        join_path(session_dir, dir)
      }
      join_path(base, "inbox.jsonl")
    }
    None => join_path(join_path(session_dir, HUMAN_DIR), "inbox.jsonl")
  }
}

///|
/// Where a person's words go for a session identified by id, from the *outside*.
///
/// Two doors write here — the console API and `limes say` — and they used to disagree.
/// The rule, in order:
///
/// 1. `LIMES_HUMAN_DIR`, when the deployment moved it (absolute, or relative to the session).
/// 2. `<home>/human/<id>/`, when it exists — the shape both launchers create.
/// 3. `<session>/human/` — the default for a session started by hand.
pub fn human_inbox_for(home : String, session : String) -> String {
  let session_dir = join_path(join_path(home, "sessions"), session)
  match @env.get_env_var("LIMES_HUMAN_DIR") {
    Some(_) => human_inbox_path(session_dir)
    None => {
      let launched = join_path(join_path(home, HUMAN_DIR), session)
      if path_is_dir(launched) {
        join_path(launched, "inbox.jsonl")
      } else {
        join_path(join_path(session_dir, HUMAN_DIR), "inbox.jsonl")
      }
    }
  }
}

///|
/// Append one line to a session's human channel, creating the directory if needed.
///
/// One message is one line: the inbox is line-oriented and the host drains it at a turn
/// boundary. Append, never truncate — a restart must not lose a conversation. This is the
/// low-level door used by the console API and `limes say`; it writes `text + "\n"` as
/// given (the Rust `limes_session::send_human`), with no trimming or blank check. Use
/// `Session::send_human` when the line comes from a person directly.
pub fn send_human(
  home : String,
  session : String,
  text : String,
) -> Result[Unit, String] {
  append_human_line(human_inbox_for(home, session), text)
}

///|
/// Append one line to a human channel whose directory has already been resolved (the
/// launcher's shared-claim `<human_dir>/inbox.jsonl`). Creates `human_dir` if needed;
/// writes `text + "\n"` as given, like `send_human`.
pub fn send_human_at(human_dir : String, text : String) -> Result[Unit, String] {
  append_human_line(join_path(human_dir, "inbox.jsonl"), text)
}

///|
/// The intake-idempotency sidecar beside a session's resolved human inbox:
/// `requests.jsonl` in the same directory as `inbox.jsonl`. It records the opaque
/// `request_id` keys already accepted by a message writer (the console API and
/// `limes say`); the file is per session and append-only.
pub fn human_requests_path(home : String, session : String) -> String {
  join_path(parent_path(human_inbox_for(home, session)), "requests.jsonl")
}

///|
/// Whether a human-intake key is already recorded for this session. Reads tolerate a
/// missing or unreadable sidecar and skip unparseable lines; only an exact
/// `request_id` match counts. A reused key means the first accepted message is the
/// result, so the caller appends nothing.
pub fn find_human_request(
  home : String,
  session : String,
  request_id : String,
) -> Bool {
  let path = human_requests_path(home, session)
  // Decode lossily so a torn multibyte append only invalidates its own line; earlier
  // accepted keys still match and a damaged line is skipped by the JSON parse below.
  let bytes = @fs.read_file(path) catch { _ => return false }
  let text = @utf8.decode_lossy(bytes)
  for raw in text.split("\n") {
    let line = raw.trim(chars=WHITESPACE).to_owned()
    if line.is_empty() {
      continue
    }
    let value = match parse_json(line) {
      Some(value) => value
      None => continue
    }
    match json_string_field(value, "request_id") {
      Some(recorded) => if recorded == request_id { return true }
      None => ()
    }
  }
  false
}

///|
/// Record one human-intake key in the session's `requests.jsonl` sidecar as a compact
/// `{"request_id":"…"}` line, creating the directory if needed. Append-only, never
/// truncating. The caller writes the message first and reports a loud error if this
/// fails: the message is already in the inbox, so a retry may duplicate it.
pub fn record_human_request(
  home : String,
  session : String,
  request_id : String,
) -> Result[Unit, String] {
  let path = human_requests_path(home, session)
  let line = "{\"request_id\":" +
    @json.Json::string(request_id).stringify() +
    "}"
  append_human_line(path, line)
}

// ---------------------------------------------------------------------------------------
// Session.
// ---------------------------------------------------------------------------------------

///|
/// One open session directory.
///
/// Cheap to construct: opening does not read anything, so a caller can open on every tick.
#derive(Debug)
pub struct Session {
  dir : String
}

///|
/// One background task of a session, as `log/tasks/index.jsonl` records it.
#derive(Eq, Debug)
pub(all) struct Task {
  /// The ledger's task id (a `u32` in Rust).
  id : UInt32
  /// `shell` or `agent`.
  kind : String
  /// Which harness ran it, for an `agent` task; `None` for a shell task and for records
  /// written before harnesses were chosen at delegation time.
  harness : String?
  /// Log path (shell) or session directory (agent), relative to the session.
  at : String
  /// `running`, `done`, `failed`, `cancelled`.
  state : String
  /// The agent's summary or the shell task's log path, when it ended.
  output : String?
}

///|
/// One session as `Session::list` reports it.
#derive(Eq, Debug)
pub(all) struct SessionInfo {
  /// The session's directory.
  dir : String
  /// Its metadata, with defaults for missing fields.
  meta : Meta
  /// Whether the host currently holds the session's lock.
  running : Bool
}

///|
/// Open the session at `dir`.
///
/// Fails only when `dir` is not a directory. Everything inside it is optional — a brand
/// new session has no transcript yet, and a torn file reads as an absence.
pub fn Session::open(dir : String) -> Result[Session, String] {
  if !path_is_dir(dir) {
    return Err("no session directory at \{dir}")
  }
  Ok({ dir, })
}

///|
/// The session's directory.
pub fn Session::dir(self : Session) -> String {
  self.dir
}

///|
/// The session id from `meta.json`, falling back to the directory name.
pub fn Session::id(self : Session) -> String {
  let meta = self.meta()
  if meta.session != "" {
    meta.session
  } else {
    path_basename(self.dir)
  }
}

///|
/// The metadata, with defaults for anything missing.
pub fn Session::meta(self : Session) -> Meta {
  Meta::load(self.dir)
}

///|
/// The transcript: `memory/transcript.json`, or the pre-M2 `transcript.json` when
/// the session has not been opened by a host since the move. The model's working
/// memory, not evidence.
///
/// The canonical path wins when both exist — the host moves the old file into
/// `memory/` at run start and leaves the old name as a symlink. A legacy session is
/// still read through the old path, and a symlinked transcript is followed.
pub fn Session::transcript_path(self : Session) -> String {
  let canonical = join_path(join_path(self.dir, MEMORY_DIR), "transcript.json")
  if path_is_file(canonical) {
    canonical
  } else {
    join_path(self.dir, "transcript.json")
  }
}

///|
/// `log/tasks/index.jsonl`: the append-only record of background tasks.
pub fn Session::ledger_path(self : Session) -> String {
  join_path(join_path(join_path(self.dir, "log"), "tasks"), "index.jsonl")
}

///|
/// `exec.jsonl`: what the host actually ran, chained. Written by the host, not the model.
pub fn Session::exec_log_path(self : Session) -> String {
  join_path(self.dir, "exec.jsonl")
}

///|
/// `human/inbox.jsonl` (or wherever `LIMES_HUMAN_DIR` moved it).
pub fn Session::human_inbox_path(self : Session) -> String {
  human_inbox_path(self.dir)
}

///|
/// `<session>/host.pid`: the pid of the host running this session, when one is.
pub fn Session::host_pid_path(self : Session) -> String {
  join_path(self.dir, HOST_PID_FILE)
}

///|
/// The old stop-file path.
///
/// Kept only so callers ported from the Rust reader still compile; it no longer names
/// anything the host reads, and writing `stop` changes nothing. Use `request_stop`,
/// which signals the host.
#deprecated("there is no stop file any more; use Session::request_stop (SIGUSR1 to host.pid)")
pub fn Session::stop_path(self : Session) -> String {
  join_path(self.dir, "stop")
}

///|
/// Whether the host currently holds the session's lock.
pub fn Session::is_running(self : Session) -> Bool {
  is_running(self.dir)
}

///|
/// The background tasks this session started, as the ledger records them.
///
/// `log/tasks/index.jsonl` is append-only: a `start` line and, if the task ended, an
/// `end` line with the state. This merges the two by id so a caller sees one row per
/// task, and keeps `harness` from the start line: that is the field that says *which
/// loop approached a subtask*, which is otherwise invisible outside the transcript.
pub fn Session::tasks(self : Session) -> Array[Task] {
  let tasks : Array[Task] = []
  let text = match read_text_strict(self.ledger_path()) {
    Some(text) => text
    None => return tasks
  }
  for raw in text.split("\n") {
    let line = raw.trim(chars=WHITESPACE)
    if line.is_empty() {
      continue
    }
    let value = match parse_json(line.to_owned()) {
      Some(value) => value
      None => continue
    }
    let id = match json_u64(json_field(value, "id")) {
      Some(id) => id.to_uint()
      None => continue
    }
    let event = json_string_field(value, "event").unwrap_or("")
    if event == "start" {
      tasks.push({
        id,
        kind: json_string_field(value, "kind").unwrap_or(""),
        harness: json_string_field(value, "harness"),
        at: json_string_field(value, "at").unwrap_or(""),
        state: "running",
        output: None,
      })
    } else if event == "end" {
      let state = json_string_field(value, "state").unwrap_or("done")
      let output = json_string_field(value, "output")
      let mut found = false
      for index in 0..<tasks.length() {
        if !found && tasks[index].id == id {
          tasks[index] = {
            id: tasks[index].id,
            kind: tasks[index].kind,
            harness: tasks[index].harness,
            at: tasks[index].at,
            state,
            output,
          }
          found = true
        }
      }
      if !found {
        tasks.push({
          id,
          kind: json_string_field(value, "kind").unwrap_or(""),
          harness: json_string_field(value, "harness"),
          at: json_string_field(value, "at").unwrap_or(""),
          state,
          output,
        })
      }
    }
  }
  tasks
}

///|
/// The session's timeline, optionally skipping everything up to `since`.
///
/// `since` is the last `seq` the caller has already seen: the returned events all
/// have a greater `seq`. Their `seq` values are absolute, so paging composes.
pub fn Session::timeline(self : Session, since : Int32?) -> Array[Event] {
  build_timeline(self, since)
}

///|
/// A cheap fingerprint of the files the timeline is built from: `(len, mtime_ms)` for
/// the transcript, the task ledger and the exec record. Used to skip re-parsing an
/// unchanged session; missing files fingerprint as zeroes.
pub fn Session::source_stamp(self : Session) -> SourceStamp {
  let (transcript_len, transcript_mtime) = file_stamp(self.transcript_path())
  let (ledger_len, ledger_mtime) = file_stamp(self.ledger_path())
  let (exec_len, exec_mtime) = file_stamp(self.exec_log_path())
  {
    transcript_len,
    transcript_mtime,
    ledger_len,
    ledger_mtime,
    exec_len,
    exec_mtime,
  }
}

///|
/// Send one line to the human's inbox: `<session>/human/inbox.jsonl`, or the
/// directory `LIMES_HUMAN_DIR` names (absolute, or relative to the session).
///
/// Trailing newlines are stripped, and an empty or whitespace-only line is refused
/// (one message is one line). Append-only by construction; the directories are created
/// if they do not exist yet. The transcript is never touched.
pub fn Session::send_human(
  self : Session,
  line : String,
) -> Result[Unit, String] {
  let text = line.trim_end(chars="\r\n").to_owned()
  if trim_ws(text).is_empty() {
    return Err("refusing to send an empty message to the human inbox")
  }
  append_human_line(self.human_inbox_path(), text)
}

///|
/// Ask the running host to stop the command that is in flight: send SIGUSR1 to the pid
/// it published in `<session>/host.pid`.
///
/// This is the person's brake, not a model affordance: the host turns it into exit 130
/// for that command and the run continues. It returns `Ok(())` **only when the signal
/// was delivered** — a missing, malformed or stale pid file is an error, and a stale
/// one is refused before signalling: `kill(pid, 0)` proves the pid exists, and a
/// best-effort `/proc/<pid>/cmdline` check proves it is still a limes process, so a
/// reused pid does not aim the brake at something unrelated.
///
/// The error strings follow Rust's anyhow context chain: the missing/unreadable
/// `host.pid` message appends the io error (`: No such file or directory (os error
/// 2)`, `: Is a directory (os error 21)`, `: stream did not contain valid UTF-8`),
/// and the malformed-pid message appends the `ParseIntError` text (`: invalid digit
/// found in string`, `: cannot parse integer from empty string`, `: number too
/// large/small to fit in target type`). Stale-pid and invalid-pid errors are direct
/// `anyhow!` errors and carry no inner suffix.
///
/// Unix only. There is no soft stop on a platform without SIGUSR1.
pub fn Session::request_stop(self : Session) -> Result[Unit, String] {
  let path = self.host_pid_path()
  let text = match read_text_for_stop(path) {
    Ok(text) => text
    Err(reason) =>
      return Err(
        "no running host for this session (\{path} is missing; only a live `limes run` publishes it): \{reason}",
      )
  }
  let trimmed = trim_ws(text)
  let pid = match parse_i32_decimal_detailed(trimmed) {
    Ok(pid) => pid
    Err(reason) =>
      return Err(
        "\{path} does not name a process id: \{rust_debug_string(trimmed)}: \{reason}",
      )
  }
  if pid <= 0 {
    return Err("\{path} names an invalid pid \{pid}")
  }
  if !host_is_live(pid) {
    return Err(
      "\{path} names pid \{pid}, which is not a running limes host; the file is stale",
    )
  }
  let err = send_sigusr1(pid)
  if err != 0 {
    return Err(
      "could not send SIGUSR1 to host pid \{pid}: \{os_error_text(err)} (os error \{err})",
    )
  }
  Ok(())
}

///|
/// Whether the host currently holds the session's lock.
///
/// A lock file is held for the length of a run, so asking the kernel about it is what
/// "live" means. The file itself survives the run; the lock does not.
pub fn is_running(dir : String) -> Bool {
  lock_is_held_ffi(@utf8.encode(join_path(dir, ".lock"))) != 0
}

///|
/// The session id (`meta.json`'s `session` field; listing skips sessions without one).
pub fn SessionInfo::id(self : SessionInfo) -> String {
  self.meta.session
}

///|
/// Open this session.
pub fn SessionInfo::session(self : SessionInfo) -> Result[Session, String] {
  Session::open(self.dir)
}

///|
/// List the sessions under `home/sessions`, newest first (by `started`, then id).
///
/// Directories without a readable `meta.json`, and directories whose metadata has no
/// session id, are not sessions and are skipped. An unreadable root is an empty list,
/// not an error: on a fresh install there is nothing there yet.
pub fn Session::list(home : String) -> Array[SessionInfo] {
  let out : Array[SessionInfo] = []
  let sessions_dir = join_path(home, "sessions")
  let names = match list_dir_names(sessions_dir) {
    Some(names) => names
    None => return out
  }
  for name in names {
    let dir = join_path(sessions_dir, name)
    if path_is_dir(dir) {
      let meta = Meta::load(dir)
      if meta.session != "" {
        out.push({ dir, meta, running: is_running(dir), })
      }
    }
  }
  out.sort_by(fn(left, right) {
    // compare_utf8, not Compare: Rust's String Ord is byte-lexicographic, while
    // MoonBit's Compare for String is shortlex (shorter first) and would order
    // epoch:90 before epoch:100.
    let by_started = compare_utf8(right.meta.started, left.meta.started)
    if by_started != 0 {
      by_started
    } else {
      compare_utf8(left.meta.session, right.meta.session)
    }
  })
  out
}
