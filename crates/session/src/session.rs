//! A session directory: open it, list its siblings, read what it holds, and send the two
//! things a person is allowed to send from outside (an inbox line and a stop request).

use std::io::Write;
use std::path::{Path, PathBuf};

use anyhow::{anyhow, Context, Result};

use crate::meta::Meta;
use crate::timeline::{self, Event};
use crate::{HUMAN_DIR, MEMORY_DIR};

/// The file a running host publishes its pid to, so a person's brake can reach it.
///
/// The same name the host uses (`HOST_PID_FILE` in `crates/host/src/agent_host.rs`). There is
/// no stop *file* any more: a model's command can write anywhere in its session directory, so
/// a writable `stop` file let the command forge the person's brake. A pid file it can read is
/// not a brake it can pull — [`Session::request_stop`] sends a signal, not a file write.
pub const HOST_PID_FILE: &str = "host.pid";

/// One open session directory.
///
/// Cheap to construct: opening does not read anything, so a caller can open on every tick.
#[derive(Debug, Clone)]
pub struct Session {
    dir: PathBuf,
}

impl Session {
    /// Open the session at `dir`.
    ///
    /// Fails only when `dir` is not a directory. Everything inside it is optional — a brand
    /// new session has no transcript yet, and a torn file reads as an absence.
    pub fn open(dir: &Path) -> Result<Self> {
        if !dir.is_dir() {
            return Err(anyhow!("no session directory at {}", dir.display()));
        }
        Ok(Self {
            dir: dir.to_path_buf(),
        })
    }

    /// The session's directory.
    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// The session id from `meta.json`, falling back to the directory name.
    pub fn id(&self) -> String {
        let meta = self.meta();
        if !meta.session.is_empty() {
            return meta.session;
        }
        self.dir
            .file_name()
            .map(|name| name.to_string_lossy().to_string())
            .unwrap_or_default()
    }

    /// The metadata, with defaults for anything missing.
    pub fn meta(&self) -> Meta {
        Meta::load(&self.dir)
    }

    /// The transcript: `memory/transcript.json`, or the pre-M2 `transcript.json` when the
    /// session has not been opened by a host since the move. The model's working memory, not
    /// evidence.
    ///
    /// The canonical path wins when both exist — the host moves the old file into `memory/`
    /// at run start and leaves the old name as a symlink, so this is the one file a reader
    /// and a command's `$LIMES_TRANSCRIPT` both name. A legacy session is still read through
    /// the old path, and a symlinked transcript is simply followed by `read_to_string`.
    pub fn transcript_path(&self) -> PathBuf {
        let canonical = self.dir.join(MEMORY_DIR).join("transcript.json");
        if canonical.is_file() {
            return canonical;
        }
        self.dir.join("transcript.json")
    }

    /// `log/tasks/index.jsonl`: the append-only record of background tasks.
    pub fn ledger_path(&self) -> PathBuf {
        self.dir.join("log").join("tasks").join("index.jsonl")
    }

    /// `exec.jsonl`: what the host actually ran, chained. Written by the host, not the model.
    pub fn exec_log_path(&self) -> PathBuf {
        self.dir.join("exec.jsonl")
    }

    /// `human/inbox.jsonl` (or wherever `LIMES_HUMAN_DIR` moved it).
    pub fn human_inbox_path(&self) -> PathBuf {
        human_inbox_path(&self.dir)
    }

    /// `<session>/host.pid`: the pid of the host running this session, when one is.
    pub fn host_pid_path(&self) -> PathBuf {
        self.dir.join(HOST_PID_FILE)
    }

    /// The old stop-file path.
    ///
    /// Kept so callers still compile, but it no longer names anything the host reads: writing
    /// `stop` changes nothing. Use [`Session::request_stop`], which signals the host.
    #[deprecated(
        note = "there is no stop file any more; use Session::request_stop (SIGUSR1 to host.pid)"
    )]
    pub fn stop_path(&self) -> PathBuf {
        self.dir.join("stop")
    }

    /// Whether the host currently holds the session's lock.
    pub fn is_running(&self) -> bool {
        is_running(&self.dir)
    }

    /// The background tasks this session started, as the ledger records them.
    ///
    /// `log/tasks/index.jsonl` is append-only: a `start` line and, if the task ended, an
    /// `end` line with the state. This merges the two by id so a caller sees one row per
    /// task, and keeps `harness` from the start line: that is the field that says *which
    /// loop approached a subtask*, which is otherwise invisible outside the transcript.
    pub fn tasks(&self) -> Vec<Task> {
        let text = match std::fs::read_to_string(self.ledger_path()) {
            Ok(text) => text,
            Err(_) => return Vec::new(),
        };
        let mut tasks: Vec<Task> = Vec::new();
        for line in text.lines() {
            let line = line.trim();
            if line.is_empty() {
                continue;
            }
            let Ok(value) = serde_json::from_str::<serde_json::Value>(line) else {
                continue;
            };
            let Some(id) = value["id"].as_u64() else {
                continue;
            };
            let id = id as u32;
            let event = value["event"].as_str().unwrap_or("");
            match event {
                "start" => tasks.push(Task {
                    id,
                    kind: value["kind"].as_str().unwrap_or("").to_string(),
                    harness: value["harness"].as_str().map(str::to_string),
                    at: value["at"].as_str().unwrap_or("").to_string(),
                    state: "running".to_string(),
                    output: None,
                }),
                "end" => {
                    let state = value["state"].as_str().unwrap_or("done").to_string();
                    let output = value["output"].as_str().map(str::to_string);
                    match tasks.iter_mut().find(|task| task.id == id) {
                        Some(task) => {
                            task.state = state;
                            task.output = output;
                        }
                        None => tasks.push(Task {
                            id,
                            kind: value["kind"].as_str().unwrap_or("").to_string(),
                            harness: value["harness"].as_str().map(str::to_string),
                            at: value["at"].as_str().unwrap_or("").to_string(),
                            state,
                            output,
                        }),
                    }
                }
                _ => {}
            }
        }
        tasks
    }

    /// The session's timeline, optionally skipping everything up to `since`.
    ///
    /// `since` is the last `seq` the caller has already seen: the returned events all have
    /// a greater `seq`. Their `seq` values are absolute, so paging composes.
    pub fn timeline(&self, since: Option<usize>) -> Vec<Event> {
        timeline::build(self, since)
    }

    /// A cheap fingerprint of the files the timeline is built from: `(len, mtime_ms)` for
    /// the transcript, the task ledger, and the exec record. Used to skip re-parsing an unchanged
    /// session; missing files fingerprint as zeroes.
    pub fn source_stamp(&self) -> (u64, u64, u64, u64, u64, u64) {
        let (transcript_len, transcript_mtime) = stamp(&self.transcript_path());
        let (ledger_len, ledger_mtime) = stamp(&self.ledger_path());
        let (exec_len, exec_mtime) = stamp(&self.exec_log_path());
        (
            transcript_len,
            transcript_mtime,
            ledger_len,
            ledger_mtime,
            exec_len,
            exec_mtime,
        )
    }

    /// Send one line to the human's inbox: `<session>/human/inbox.jsonl`, or the directory
    /// `LIMES_HUMAN_DIR` names (absolute, or relative to the session) — the same resolution
    /// the host uses when reading.
    ///
    /// Append-only by construction; the directories are created if they do not exist yet.
    /// The transcript is never touched.
    pub fn send_human(&self, line: &str) -> Result<()> {
        let line = line.trim_end_matches(['\n', '\r']);
        if line.trim().is_empty() {
            return Err(anyhow!("refusing to send an empty message to the human inbox"));
        }
        let path = self.human_inbox_path();
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)
                .with_context(|| format!("could not create {}", parent.display()))?;
        }
        let mut file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&path)
            .with_context(|| format!("could not open {}", path.display()))?;
        writeln!(file, "{line}")
            .with_context(|| format!("could not append to {}", path.display()))?;
        Ok(())
    }

    /// Ask the running host to stop the command that is in flight: send SIGUSR1 to the pid it
    /// published in `<session>/host.pid`.
    ///
    /// This is the person's brake, not a model affordance: the host turns it into exit 130
    /// for that command and the run continues. It returns `Ok(())` **only when the signal was
    /// delivered** — a missing, malformed or stale pid file is an error, and a stale one is
    /// refused before signalling: `kill(pid, 0)` proves the pid exists, and a best-effort
    /// `/proc/<pid>/cmdline` check proves it is still a limes process, so a reused pid does
    /// not aim the brake at something unrelated.
    ///
    /// Unix only. There is no soft stop on a platform without SIGUSR1.
    pub fn request_stop(&self) -> Result<()> {
        #[cfg(unix)]
        {
            let path = self.host_pid_path();
            let text = std::fs::read_to_string(&path).with_context(|| {
                format!(
                    "no running host for this session ({} is missing; only a live `limes run` publishes it)",
                    path.display()
                )
            })?;
            let pid: i32 = text.trim().parse().with_context(|| {
                format!(
                    "{} does not name a process id: {:?}",
                    path.display(),
                    text.trim()
                )
            })?;
            if pid <= 0 {
                return Err(anyhow!("{} names an invalid pid {pid}", path.display()));
            }
            if !host_is_live(pid) {
                return Err(anyhow!(
                    "{} names pid {pid}, which is not a running limes host; the file is stale",
                    path.display()
                ));
            }
            // SAFETY: `kill` has no memory-safety preconditions. `pid` was read from the
            // session's pid file and checked above against `/proc`, so this cannot signal an
            // unrelated process that inherited the number.
            let rc = unsafe { libc::kill(pid, libc::SIGUSR1) };
            if rc != 0 {
                let error = std::io::Error::last_os_error();
                return Err(anyhow!("could not send SIGUSR1 to host pid {pid}: {error}"));
            }
            Ok(())
        }
        #[cfg(not(unix))]
        {
            Err(anyhow!(
                "this platform has no SIGUSR1, so there is no soft stop: stop the session instead"
            ))
        }
    }

    /// List the sessions under `home/sessions`, newest first (by `started`, then id).
    ///
    /// Directories without a readable `meta.json`, and directories whose metadata has no
    /// session id, are not sessions and are skipped. An unreadable root is an empty list,
    /// not an error: on a fresh install there is nothing there yet.
    pub fn list(home: &Path) -> Vec<SessionInfo> {
        let mut out = Vec::new();
        let Ok(entries) = std::fs::read_dir(home.join("sessions")) else {
            return out;
        };
        for entry in entries.flatten() {
            let dir = entry.path();
            if !dir.is_dir() {
                continue;
            }
            let meta = Meta::load(&dir);
            if meta.session.is_empty() {
                continue;
            }
            out.push(SessionInfo {
                running: is_running(&dir),
                dir,
                meta,
            });
        }
        out.sort_by(|a, b| {
            b.meta
                .started
                .cmp(&a.meta.started)
                .then_with(|| a.meta.session.cmp(&b.meta.session))
        });
        out
    }
}

/// Is `pid` still the limes process that published it?
///
/// `kill(pid, 0)` alone is not enough: a crashed run leaves `host.pid` behind and the kernel
/// reuses pids, so signalling a number without asking who holds it could stop an unrelated
/// process. `/proc/<pid>/cmdline` is the cheapest proof available and needs no privilege.
#[cfg(unix)]
fn host_is_live(pid: i32) -> bool {
    // SAFETY: signal 0 has no effect beyond asking the kernel whether the pid exists.
    if unsafe { libc::kill(pid, 0) } != 0 {
        return false;
    }
    let Ok(raw) = std::fs::read(format!("/proc/{pid}/cmdline")) else {
        // No procfs: liveness is all that is available here, and the caller still signals
        // only a pid it read from the session's own file.
        return true;
    };
    let argv0 = raw.split(|byte| *byte == 0).next().unwrap_or(&[]);
    let argv0 = String::from_utf8_lossy(argv0);
    Path::new(argv0.as_ref())
        .file_name()
        .map(|name| name.to_string_lossy().contains("limes"))
        .unwrap_or(false)
}

/// One background task of a session, as `log/tasks/index.jsonl` records it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Task {
    pub id: u32,
    /// `shell` or `agent`.
    pub kind: String,
    /// Which harness ran it, for an `agent` task; `None` for a shell task and for records
    /// written before harnesses were chosen at delegation time.
    pub harness: Option<String>,
    /// Log path (shell) or session directory (agent), relative to the session.
    pub at: String,
    /// `running`, `done`, `failed`, `cancelled`.
    pub state: String,
    /// The agent's summary or the shell task's log path, when it ended.
    pub output: Option<String>,
}

/// One session as [`Session::list`] reports it.
#[derive(Debug, Clone)]
pub struct SessionInfo {
    /// The session's directory.
    pub dir: PathBuf,
    /// Its metadata, with defaults for missing fields.
    pub meta: Meta,
    /// Whether the host currently holds the session's lock.
    pub running: bool,
}

impl SessionInfo {
    /// The session id (`meta.json`'s `session` field; listing skips sessions without one).
    pub fn id(&self) -> &str {
        &self.meta.session
    }

    /// Open this session.
    pub fn session(&self) -> Result<Session> {
        Session::open(&self.dir)
    }
}

/// Resolve the human inbox the way the host does (`session_inbox` in `host/src/agent_host.rs`):
///
/// - `LIMES_HUMAN_DIR`, when set, replaces the location outright — absolute as-is, a
///   relative path joined onto the session directory.
/// - Otherwise it is `<session>/human/inbox.jsonl`.
///
/// The legacy `<session>/inbox.jsonl` is deliberately not written: the host switches to the
/// new location the moment this file exists, and P0-2 made the new location the one owner.
pub fn human_inbox_path(session_dir: &Path) -> PathBuf {
    if let Some(dir) = std::env::var_os("LIMES_HUMAN_DIR") {
        let dir = PathBuf::from(dir);
        let dir = if dir.is_absolute() {
            dir
        } else {
            session_dir.join(dir)
        };
        return dir.join("inbox.jsonl");
    }
    session_dir.join(HUMAN_DIR).join("inbox.jsonl")
}

/// Where a person's words go for a session identified by id, from the *outside*.
///
/// Two doors write here — the console API and `limes say` — and they used to disagree,
/// which is worse than either choice: the console wrote `<home>/human/<id>/` (the directory a
/// launched agent mounts read-only at `/human`) while everything else wrote
/// `<session>/human/`. A message sent from the terminal to a console-launched session landed
/// in a file the host never reads, and the terminal said it was delivered.
///
/// The rule, in order:
///
/// 1. `LIMES_HUMAN_DIR`, when the deployment moved it (absolute, or relative to the session).
/// 2. `<home>/human/<id>/`, when it exists — the shape both launchers create.
/// 3. `<session>/human/` — the default for a session started by hand.
pub fn human_inbox_for(home: &Path, session: &str) -> PathBuf {
    let session_dir = home.join("sessions").join(session);
    if std::env::var_os("LIMES_HUMAN_DIR").is_some() {
        return human_inbox_path(&session_dir);
    }
    let launched = home.join("human").join(session);
    if launched.is_dir() {
        return launched.join("inbox.jsonl");
    }
    session_dir.join(HUMAN_DIR).join("inbox.jsonl")
}

/// Append one line to a session's human channel, creating the directory if needed.
///
/// One message is one line: the inbox is line-oriented and the host drains it at a turn
/// boundary. Append, never truncate — a restart must not lose a conversation.
pub fn send_human(home: &Path, session: &str, text: &str) -> std::io::Result<()> {
    let path = human_inbox_for(home, session);
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    use std::io::Write;
    let mut file = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)?;
    writeln!(file, "{text}")
}

/// The idempotency sidecar that sits beside a session's resolved human inbox.
///
/// `requests.jsonl` is in the same directory as `inbox.jsonl`; each line is one compact
/// `{"request_id":"<opaque key>"}`. It is append-only and shared by the two intake doors:
/// the console's `POST /api/sessions/<id>/messages` and `limes say --request-id`.
fn human_requests_path(home: &Path, session: &str) -> PathBuf {
    human_inbox_for(home, session).with_file_name("requests.jsonl")
}

/// Has `request_id` already been recorded for this session?
///
/// Reads `requests.jsonl` beside the resolved human inbox, skips lines that are not valid
/// JSON, and matches the key exactly. A missing or unreadable sidecar means nothing has been
/// recorded yet.
pub fn human_request_recorded(home: &Path, session: &str, request_id: &str) -> bool {
    let path = human_requests_path(home, session);
    let Ok(contents) = std::fs::read_to_string(&path) else {
        return false;
    };
    contents.lines().any(|line| {
        serde_json::from_str::<serde_json::Value>(line)
            .ok()
            .and_then(|value| {
                value
                    .get("request_id")
                    .and_then(|id| id.as_str())
                    .map(|key| key == request_id)
            })
            .unwrap_or(false)
    })
}

/// Append one `request_id` line to the session's sidecar, creating its directory if needed.
///
/// The caller writes the message to `inbox.jsonl` **first**: a sidecar failure is reported
/// loudly because a retry may then deliver the message again (at-least-once). The key is
/// serialised with `serde_json` so any characters stay on one JSON line.
pub fn record_human_request(home: &Path, session: &str, request_id: &str) -> std::io::Result<()> {
    let path = human_requests_path(home, session);
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let mut file = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)?;
    let line = serde_json::json!({ "request_id": request_id });
    writeln!(file, "{line}")
}

/// A lock file is held for the length of a run, so asking the kernel about it is what
/// "live" means. The file itself survives the run; the lock does not.
#[cfg(unix)]
pub fn is_running(dir: &Path) -> bool {
    use std::os::unix::io::AsRawFd;

    extern "C" {
        #[link_name = "flock"]
        fn flock(fd: i32, operation: i32) -> i32;
    }

    const LOCK_EX: i32 = 2;
    const LOCK_NB: i32 = 4;

    let lock = dir.join(".lock");
    if !lock.exists() {
        return false;
    }
    // LOCK_NB: success means nobody holds it (so the session is idle); failure means the
    // host is live. Dropping the file releases whatever we took.
    match std::fs::File::open(&lock) {
        Ok(file) => {
            let rc = unsafe { flock(file.as_raw_fd(), LOCK_EX | LOCK_NB) };
            rc != 0
        }
        Err(_) => false,
    }
}

/// Without `flock` there is no dependable answer, so claim nothing.
#[cfg(not(unix))]
pub fn is_running(_dir: &Path) -> bool {
    false
}

fn stamp(path: &Path) -> (u64, u64) {
    let Ok(meta) = std::fs::metadata(path) else {
        return (0, 0);
    };
    let mtime = meta
        .modified()
        .ok()
        .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|elapsed| elapsed.as_millis() as u64)
        .unwrap_or(0);
    (meta.len(), mtime)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Mutex, MutexGuard};

    /// `LIMES_HUMAN_DIR` is process-global; the tests that resolve the inbox take turns.
    static ENV_LOCK: Mutex<()> = Mutex::new(());

    struct TempHome {
        root: PathBuf,
        saved_human_dir: Option<std::ffi::OsString>,
        _guard: MutexGuard<'static, ()>,
    }

    impl TempHome {
        fn new(tag: &str) -> Self {
            let guard = ENV_LOCK
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            let saved = std::env::var_os("LIMES_HUMAN_DIR");
            std::env::remove_var("LIMES_HUMAN_DIR");
            let root = std::env::temp_dir().join(format!(
                "limes-session-sidecar-{}-{tag}",
                std::process::id()
            ));
            let _ = std::fs::remove_dir_all(&root);
            std::fs::create_dir_all(&root).unwrap();
            Self {
                root,
                saved_human_dir: saved,
                _guard: guard,
            }
        }

        fn home(&self) -> &Path {
            &self.root
        }
    }

    impl Drop for TempHome {
        fn drop(&mut self) {
            match &self.saved_human_dir {
                Some(value) => std::env::set_var("LIMES_HUMAN_DIR", value),
                None => std::env::remove_var("LIMES_HUMAN_DIR"),
            }
            let _ = std::fs::remove_dir_all(&self.root);
        }
    }

    #[test]
    fn request_keys_are_recorded_once_and_matched_exactly() {
        let home = TempHome::new("recorded");
        let h = home.home();
        assert!(!human_request_recorded(h, "s", "k1"), "no sidecar yet");

        record_human_request(h, "s", "k1").unwrap();
        assert!(human_request_recorded(h, "s", "k1"));
        assert!(
            !human_request_recorded(h, "s", "k1 "),
            "the match is exact, not trimmed"
        );
        assert!(!human_request_recorded(h, "s", "k"));
        record_human_request(h, "s", "k2").unwrap();

        let sidecar = h
            .join("sessions")
            .join("s")
            .join("human")
            .join("requests.jsonl");
        let contents = std::fs::read_to_string(&sidecar).unwrap();
        assert_eq!(
            contents, "{\"request_id\":\"k1\"}\n{\"request_id\":\"k2\"}\n",
            "one compact JSON object per line, append-only"
        );

        // A torn or hand-edited sidecar: unparseable lines are skipped, a later valid line
        // still matches, and a non-string request_id is not mistaken for a key.
        let mut file = std::fs::OpenOptions::new()
            .append(true)
            .open(&sidecar)
            .unwrap();
        writeln!(file, "not json").unwrap();
        writeln!(file, "{{\"request_id\":7}}").unwrap();
        writeln!(file, "{{\"other\":\"k3\"}}").unwrap();
        writeln!(file, "{{\"request_id\":\"k3\"}}").unwrap();
        drop(file);
        assert!(human_request_recorded(h, "s", "k3"));
        assert!(human_request_recorded(h, "s", "k2"));
        assert!(!human_request_recorded(h, "s", "k4"));
    }

    #[test]
    fn a_key_is_json_escaped_onto_one_line() {
        let home = TempHome::new("escaping");
        let key = "quote\" backslash\\ newline\n";
        record_human_request(home.home(), "s", key).unwrap();
        assert!(
            human_request_recorded(home.home(), "s", key),
            "the key round-trips through JSON escaping"
        );
        let contents = std::fs::read_to_string(human_requests_path(home.home(), "s")).unwrap();
        assert_eq!(
            contents.lines().count(),
            1,
            "an escaped key stays on one physical line: {contents:?}"
        );
        assert!(contents.ends_with('\n'));
    }

    #[test]
    fn the_sidecar_sits_beside_the_launched_human_inbox() {
        let home = TempHome::new("launched");
        let launched = home.home().join("human").join("launched");
        std::fs::create_dir_all(&launched).unwrap();
        assert_eq!(
            human_inbox_for(home.home(), "launched"),
            launched.join("inbox.jsonl")
        );

        record_human_request(home.home(), "launched", "k1").unwrap();
        assert!(launched.join("requests.jsonl").is_file());
        assert!(
            !home.home().join("sessions").join("launched").exists(),
            "the sidecar follows the resolved inbox, not the default session dir"
        );
        assert!(human_request_recorded(home.home(), "launched", "k1"));
    }
}
