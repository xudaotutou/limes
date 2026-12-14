//! Integration tests for the shared session reader: everything goes through the public API,
//! the way the console API and `limes watch` will use it.

use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};

use limes_session::{EventKind, Session, TimelineCache};

/// `LIMES_HUMAN_DIR` is process-global, so the tests that touch the inbox take turns.
static ENV_LOCK: Mutex<()> = Mutex::new(());

fn env_lock() -> MutexGuard<'static, ()> {
    ENV_LOCK.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// A throwaway `$LIMES_HOME` tree with its own sessions directory.
struct Fixture {
    root: PathBuf,
}

impl Fixture {
    fn new(tag: &str) -> Self {
        let root = std::env::temp_dir().join(format!(
            "limes-session-test-{}-{tag}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        Self { root }
    }

    fn home(&self) -> &Path {
        &self.root
    }

    fn session_dir(&self, id: &str) -> PathBuf {
        let dir = self.root.join("sessions").join(id);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write(&self, session: &str, relative: &str, text: &str) {
        let path = self.session_dir(session).join(relative);
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent).unwrap();
        }
        std::fs::write(path, text).unwrap();
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

const TRANSCRIPT: &str = r#"[
    {"role":"system","content":"you are an agent"},
    {"role":"user","content":"tidy the build"},
    {"role":"assistant","content":"{\"action\":\"exec\",\"shell\":\"make\"}"},
    {"role":"user","content":"\n[exit 0]\nbuild ok"},
    {"role":"user","content":"[human] use make -j4"},
    {"role":"user","content":"[turn 1 | 5 msgs | 3s]"}
]"#;

const LEDGER: &str = r#"{"id":1,"event":"start","kind":"shell","at":"log/tasks/1.log"}
{"id":1,"event":"end","kind":"shell","at":"log/tasks/1.log","state":"done","exit":0,"output":""}
{"id":2,"event":"start","kind":"agent","at":"agents/agent-2"}
{"id":2,"event":"end","kind":"agent","at":"agents/agent-2","state":"cancelled"}
"#;

fn merged_fixture(tag: &str) -> (Fixture, Session) {
    let fixture = Fixture::new(tag);
    fixture.write("demo", "meta.json", r#"{"session":"demo","task":"tidy","started":"epoch:200"}"#);
    fixture.write("demo", "transcript.json", TRANSCRIPT);
    fixture.write("demo", "log/tasks/index.jsonl", LEDGER);
    let session = Session::open(&fixture.session_dir("demo")).unwrap();
    (fixture, session)
}

#[test]
fn the_canonical_transcript_is_read_from_the_memory_directory_first() {
    let fixture = Fixture::new("memory-first");
    fixture.write("demo", "meta.json", r#"{"session":"demo"}"#);
    fixture.write("demo", "memory/transcript.json", TRANSCRIPT);
    // A stale legacy file must not win over the canonical copy the model edits.
    fixture.write("demo", "transcript.json", r#"[{"role":"system","content":"stale"}]"#);
    let session = Session::open(&fixture.session_dir("demo")).unwrap();

    assert_eq!(
        session.transcript_path(),
        session.dir().join("memory").join("transcript.json"),
        "the canonical path wins when both names exist"
    );
    let first = session.timeline(None).into_iter().next().unwrap();
    assert_eq!(first.kind, EventKind::System);
    assert_eq!(first.detail, "you are an agent");
}

#[test]
fn a_session_that_predates_the_move_is_still_read_through_the_legacy_path() {
    let (_fixture, session) = merged_fixture("legacy-fallback");
    assert_eq!(
        session.transcript_path(),
        session.dir().join("transcript.json"),
        "with no memory/ copy, the old name is the transcript"
    );
    assert!(
        !session.timeline(None).is_empty(),
        "a pre-memory session still reads"
    );
}

#[cfg(unix)]
#[test]
fn a_transcript_that_is_a_symlink_is_read_through() {
    let fixture = Fixture::new("symlink");
    fixture.write("demo", "memory/transcript.json", TRANSCRIPT);
    let legacy = fixture.session_dir("demo").join("transcript.json");
    std::os::unix::fs::symlink("memory/transcript.json", &legacy).unwrap();
    let session = Session::open(&fixture.session_dir("demo")).unwrap();

    assert!(session.transcript_path().is_file());
    assert_eq!(
        std::fs::read_to_string(&legacy).unwrap(),
        TRANSCRIPT,
        "an older reader opening transcript.json follows the link"
    );
    let first = session.timeline(None).into_iter().next().unwrap();
    assert_eq!(first.detail, "you are an agent");
}

#[test]
fn meta_takes_defaults_for_missing_or_malformed_fields() {
    let _lock = env_lock();
    let fixture = Fixture::new("meta");
    let dir = fixture.session_dir("m");
    let session = Session::open(&dir).unwrap();

    // No meta.json at all: defaults, no panic.
    let meta = session.meta();
    assert_eq!(meta.status, "unknown");
    assert_eq!(meta.turns, 0);
    assert_eq!(meta.cost_usd, 0.0);
    assert_eq!(meta.finished, None);
    assert_eq!(meta.summary, None);
    assert!(meta.started.is_empty());

    // A partial file keeps what it has and defaults the rest.
    std::fs::write(dir.join("meta.json"), r#"{"session":"m","turns":7}"#).unwrap();
    let meta = session.meta();
    assert_eq!(meta.session, "m");
    assert_eq!(meta.turns, 7);
    assert_eq!(meta.status, "unknown");
    assert_eq!(meta.cost_usd, 0.0);
    assert_eq!(meta.in_tokens, 0);
    assert!(!meta.is_running());
    assert!(!meta.is_terminal());

    // Garbage is an absence, not a crash; the id falls back to the directory name.
    std::fs::write(dir.join("meta.json"), "not json at all").unwrap();
    let meta = session.meta();
    assert_eq!(meta.status, "unknown");
    assert!(meta.session.is_empty());
    assert_eq!(session.id(), "m");

    // A terminal status is recognised, and a wrong type is ignored rather than fatal.
    std::fs::write(
        dir.join("meta.json"),
        r#"{"session":"m","status":"done","turns":"three","cost_usd":"free","finished":"epoch:300"}"#,
    )
    .unwrap();
    let meta = session.meta();
    assert!(meta.is_terminal());
    assert_eq!(meta.finished.as_deref(), Some("epoch:300"));
    assert_eq!(meta.turns, 0, "a mistyped counter must default, not panic");
    assert_eq!(meta.cost_usd, 0.0);
}

#[test]
fn timeline_merges_the_transcript_then_the_task_ledger() {
    let (_fixture, session) = merged_fixture("order");
    let events = session.timeline(None);

    let kinds: Vec<EventKind> = events.iter().map(|event| event.kind).collect();
    assert_eq!(
        kinds,
        vec![
            EventKind::System,
            EventKind::Tool,
            EventKind::Model,
            EventKind::Tool,
            EventKind::Human,
            EventKind::Status,
            EventKind::Task,
            EventKind::Done,
            EventKind::Task,
            EventKind::Done,
        ],
        "the transcript comes first in its own order, then the ledger in its own order"
    );

    let seqs: Vec<usize> = events.iter().map(|event| event.seq).collect();
    assert_eq!(seqs, (0..events.len()).collect::<Vec<_>>());

    // The human line is shown without the guest's `[human] ` transport prefix.
    let human = events
        .iter()
        .find(|event| event.kind == EventKind::Human)
        .unwrap();
    assert_eq!(human.detail, "use make -j4");

    // Task lines are phrased by the crate, not copied as JSON.
    let details: Vec<&str> = events.iter().map(|event| event.detail.as_str()).collect();
    assert!(details.contains(&"shell task 1 started"));
    assert!(details.contains(&"shell task 1 done (exit 0)"));
    assert!(details.contains(&"agent task 2 started"));
    assert!(details.contains(&"agent task 2 cancelled"));

    // Neither source records a timestamp today, so `at` is reserved and empty.
    assert!(events.iter().all(|event| event.at.is_none()));
}

#[test]
fn timeline_since_pages_by_absolute_seq() {
    let (_fixture, session) = merged_fixture("since");
    let all = session.timeline(None);
    assert_eq!(all.len(), 10);

    let first_page = session.timeline(Some(0));
    assert_eq!(first_page.len(), 9);
    assert_eq!(first_page[0].seq, 1);

    let middle = session.timeline(Some(4));
    assert_eq!(middle.len(), 5);
    assert_eq!(middle[0].seq, 5);
    assert_eq!(middle.last().unwrap().seq, 9);

    assert!(session.timeline(Some(9)).is_empty(), "everything was seen");
    assert!(session.timeline(Some(usize::MAX)).is_empty());
}

#[test]
fn ledger_events_carry_a_timestamp_when_the_ledger_records_one() {
    let fixture = Fixture::new("ledger-ts");
    fixture.write("d", "meta.json", r#"{"session":"d"}"#);
    fixture.write(
        "d",
        "log/tasks/index.jsonl",
        "{\"id\":3,\"event\":\"end\",\"kind\":\"shell\",\"state\":\"failed\",\"error\":\"boom\",\"ts\":1796842565}\n",
    );
    let session = Session::open(&fixture.session_dir("d")).unwrap();
    let events = session.timeline(None);
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].kind, EventKind::Done);
    assert_eq!(events[0].detail, "shell task 3 failed: boom");
    assert_eq!(events[0].at.as_deref(), Some("epoch:1796842565"));
}

#[test]
fn timeline_tolerates_a_torn_transcript_and_ledger() {
    let fixture = Fixture::new("torn");
    fixture.write("t", "meta.json", r#"{"session":"t"}"#);
    // A rename caught mid-write is not valid JSON; a partial ledger line is skipped.
    fixture.write("t", "transcript.json", "[{\"role\":\"user\",\"content\":\"half");
    fixture.write(
        "t",
        "log/tasks/index.jsonl",
        "{\"id\":1,\"event\":\"start\",\"kind\":\"shell\"}\n{\"id\":2,\"event\":\"st",
    );
    let session = Session::open(&fixture.session_dir("t")).unwrap();
    let events = session.timeline(None);
    assert_eq!(events.len(), 1, "the valid start line survives the torn one");
    assert_eq!(events[0].detail, "shell task 1 started");
}

#[test]
fn send_human_appends_to_the_human_inbox_and_never_rewrites_the_transcript() {
    let _lock = env_lock();
    let previous = std::env::var_os("LIMES_HUMAN_DIR");
    std::env::remove_var("LIMES_HUMAN_DIR");

    let fixture = Fixture::new("send");
    fixture.write("demo", "meta.json", r#"{"session":"demo"}"#);
    fixture.write("demo", "transcript.json", "ORIGINAL TRANSCRIPT");
    let dir = fixture.session_dir("demo");
    let session = Session::open(&dir).unwrap();

    session.send_human("please run the tests").unwrap();
    session.send_human("and then stop").unwrap();

    let inbox = dir.join("human").join("inbox.jsonl");
    assert!(inbox.is_file(), "the inbox must be at <session>/human/inbox.jsonl");
    assert_eq!(
        std::fs::read_to_string(&inbox).unwrap(),
        "please run the tests\nand then stop\n",
        "every message is its own line, in order"
    );
    // Append-only: the legacy location is not written and the transcript is untouched.
    assert!(!dir.join("inbox.jsonl").exists());
    assert_eq!(
        std::fs::read_to_string(dir.join("transcript.json")).unwrap(),
        "ORIGINAL TRANSCRIPT"
    );

    assert!(session.send_human("").is_err(), "an empty line is refused");
    assert!(session.send_human("  \n").is_err(), "a blank line is refused");

    match previous {
        Some(value) => std::env::set_var("LIMES_HUMAN_DIR", value),
        None => std::env::remove_var("LIMES_HUMAN_DIR"),
    }
}

#[test]
fn send_human_follows_limes_human_dir_like_the_host_does() {
    let _lock = env_lock();
    let previous = std::env::var_os("LIMES_HUMAN_DIR");

    // Absolute: the location is replaced outright.
    let fixture = Fixture::new("human-dir");
    fixture.write("a", "meta.json", r#"{"session":"a"}"#);
    let dir_a = fixture.session_dir("a");
    let moved = fixture.home().join("moved-human");
    std::env::set_var("LIMES_HUMAN_DIR", &moved);
    let session = Session::open(&dir_a).unwrap();
    session.send_human("through the moved dir").unwrap();
    std::env::remove_var("LIMES_HUMAN_DIR");
    assert_eq!(
        std::fs::read_to_string(moved.join("inbox.jsonl")).unwrap(),
        "through the moved dir\n"
    );
    assert!(!dir_a.join("human").exists(), "the default location is not also written");

    // Relative: joined onto the session directory, like the host.
    fixture.write("b", "meta.json", r#"{"session":"b"}"#);
    let dir_b = fixture.session_dir("b");
    std::env::set_var("LIMES_HUMAN_DIR", "outside-human");
    let session = Session::open(&dir_b).unwrap();
    session.send_human("relative").unwrap();
    std::env::remove_var("LIMES_HUMAN_DIR");
    assert_eq!(
        std::fs::read_to_string(dir_b.join("outside-human").join("inbox.jsonl")).unwrap(),
        "relative\n"
    );

    match previous {
        Some(value) => std::env::set_var("LIMES_HUMAN_DIR", value),
        None => std::env::remove_var("LIMES_HUMAN_DIR"),
    }
}

/// A stand-in host process: `/bin/sleep` with argv[0] set to `limes`, so the crate's
/// `/proc/<pid>/cmdline` check accepts it as a limes process. SIGUSR1's default action
/// terminates it, so the child dying is proof the signal was delivered. Setting argv[0]
/// avoids copying `/bin/sleep`, which on Ubuntu 24.04 is a coreutils multicall link: a
/// copy invoked as `limes` would print `coreutils: unknown program 'limes'` and exit.
#[cfg(unix)]
struct DummyHost {
    child: std::process::Child,
}

#[cfg(unix)]
impl DummyHost {
    fn spawn(_fixture: &Fixture) -> Self {
        use std::os::unix::process::CommandExt;
        let child = std::process::Command::new("/bin/sleep")
            .arg0("limes")
            .arg("60")
            .spawn()
            .expect("spawn the dummy limes host");
        wait_until_named_limes(child.id());
        Self { child }
    }

    fn pid(&self) -> u32 {
        self.child.id()
    }

    /// Wait for the signal to land; `None` means it never arrived.
    fn wait_for_signal(&mut self) -> Option<std::process::ExitStatus> {
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        loop {
            match self.child.try_wait().expect("try_wait the dummy host") {
                Some(status) => return Some(status),
                None if std::time::Instant::now() >= deadline => return None,
                None => std::thread::sleep(std::time::Duration::from_millis(20)),
            }
        }
    }
}

/// Wait until the kernel shows the child as a `limes` process.
///
/// A real host publishes its own pid long after `execve`, but a test child is spawned and
/// inspected immediately: between `fork` and `execve`, `/proc/<pid>/cmdline` is empty, and the
/// crate's pid-reuse check correctly refuses a process it cannot identify. Waiting for the
/// name makes the fixture a host rather than a race.
#[cfg(unix)]
fn wait_until_named_limes(pid: u32) {
    if !Path::new("/proc/self/cmdline").exists() {
        // No procfs: the crate falls back to plain liveness, so there is nothing to wait for.
        return;
    }
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
        let raw = std::fs::read(format!("/proc/{pid}/cmdline")).unwrap_or_default();
        let argv0 = raw.split(|byte| *byte == 0).next().unwrap_or(&[]);
        let argv0 = String::from_utf8_lossy(argv0);
        if Path::new(argv0.as_ref())
            .file_name()
            .map(|name| name.to_string_lossy().contains("limes"))
            .unwrap_or(false)
        {
            return;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "the dummy host never appeared as a limes process"
        );
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
}

#[cfg(unix)]
impl Drop for DummyHost {
    fn drop(&mut self) {
        // A test that panicked before the signal arrived must not leave a process behind.
        if let Ok(None) = self.child.try_wait() {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }
}

#[cfg(unix)]
#[test]
fn request_stop_without_a_host_pid_is_an_error_and_writes_nothing() {
    let fixture = Fixture::new("stop-missing");
    fixture.write("demo", "meta.json", r#"{"session":"demo"}"#);
    fixture.write("demo", "transcript.json", "ORIGINAL TRANSCRIPT");
    let dir = fixture.session_dir("demo");
    let session = Session::open(&dir).unwrap();

    let error = session.request_stop().unwrap_err().to_string();
    assert!(error.contains("no running host"), "{error}");
    assert!(
        error.contains("host.pid"),
        "the error names the file it read: {error}"
    );

    // Nothing was signalled, nothing was written: no stop file (gone for good), and the
    // transcript is the model's, untouched.
    assert!(!dir.join("stop").exists(), "there is no stop file any more");
    assert_eq!(
        std::fs::read_to_string(dir.join("transcript.json")).unwrap(),
        "ORIGINAL TRANSCRIPT"
    );
}

#[cfg(unix)]
#[test]
fn request_stop_refuses_a_malformed_or_stale_pid() {
    let fixture = Fixture::new("stop-stale");
    fixture.write("demo", "meta.json", r#"{"session":"demo"}"#);
    fixture.write("demo", "transcript.json", "ORIGINAL TRANSCRIPT");
    let dir = fixture.session_dir("demo");
    let session = Session::open(&dir).unwrap();

    // Not a pid at all.
    std::fs::write(dir.join("host.pid"), "not-a-pid\n").unwrap();
    let error = session.request_stop().unwrap_err().to_string();
    assert!(error.contains("does not name a process id"), "{error}");

    // A pid no process can hold: liveness fails before any signal is sent. A crashed run
    // leaves the file behind, so refusing it is what keeps a reused pid safe.
    std::fs::write(dir.join("host.pid"), "2147483647\n").unwrap();
    let error = session.request_stop().unwrap_err().to_string();
    assert!(error.contains("stale"), "{error}");

    assert_eq!(
        std::fs::read_to_string(dir.join("transcript.json")).unwrap(),
        "ORIGINAL TRANSCRIPT"
    );
}

#[cfg(unix)]
#[test]
fn request_stop_signals_a_live_limes_process_and_leaves_the_transcript_alone() {
    let fixture = Fixture::new("stop-live");
    fixture.write("demo", "meta.json", r#"{"session":"demo"}"#);
    fixture.write("demo", "transcript.json", "ORIGINAL TRANSCRIPT");
    let dir = fixture.session_dir("demo");
    let session = Session::open(&dir).unwrap();

    let mut host = DummyHost::spawn(&fixture);
    std::fs::write(dir.join("host.pid"), format!("{}\n", host.pid())).unwrap();

    session.request_stop().unwrap();
    let status = host
        .wait_for_signal()
        .expect("the SIGUSR1 must reach the dummy host");
    assert!(
        status.code().is_none(),
        "the host dies from the signal rather than exiting: {status:?}"
    );

    assert!(!dir.join("stop").exists(), "there is no stop file any more");
    assert_eq!(
        std::fs::read_to_string(dir.join("transcript.json")).unwrap(),
        "ORIGINAL TRANSCRIPT"
    );
}

#[test]
fn list_finds_sessions_newest_first_and_skips_non_sessions() {
    let _lock = env_lock();
    let fixture = Fixture::new("list");
    fixture.write("old", "meta.json", r#"{"session":"old","started":"epoch:100"}"#);
    fixture.write("new", "meta.json", r#"{"session":"new","started":"epoch:200"}"#);
    // A directory with no meta.json is not a session yet.
    fixture.session_dir("not-yet");
    // A meta.json without a session id is not one either.
    fixture.write("nameless", "meta.json", r#"{"turns":3}"#);

    let sessions = Session::list(fixture.home());
    let ids: Vec<&str> = sessions.iter().map(|info| info.id()).collect();
    assert_eq!(ids, vec!["new", "old"], "newest started first");
    assert!(sessions.iter().all(|info| !info.running));
    assert!(sessions[0].session().is_ok());
}

#[test]
fn list_of_a_missing_home_is_empty_rather_than_an_error() {
    let _lock = env_lock();
    let missing = std::env::temp_dir().join(format!(
        "limes-session-test-{}-no-home",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&missing);
    assert!(Session::list(&missing).is_empty());
}

#[test]
fn open_refuses_a_missing_directory() {
    let _lock = env_lock();
    let missing = std::env::temp_dir().join(format!(
        "limes-session-test-{}-missing-session",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&missing);
    assert!(Session::open(&missing).is_err());
}

#[test]
fn the_timeline_cache_refreshes_only_when_a_source_changed() {
    let fixture = Fixture::new("cache");
    fixture.write("demo", "meta.json", r#"{"session":"demo"}"#);
    fixture.write("demo", "transcript.json", r#"[{"role":"user","content":"one"}]"#);
    let dir = fixture.session_dir("demo");
    let session = Session::open(&dir).unwrap();

    let mut cache = TimelineCache::new();
    assert_eq!(cache.events(&session).len(), 1);
    // Same fingerprint: the cached copy is reused.
    assert_eq!(cache.events(&session).len(), 1);

    std::fs::write(
        dir.join("transcript.json"),
        r#"[{"role":"user","content":"one"},{"role":"assistant","content":"two"}]"#,
    )
    .unwrap();
    let events = cache.events(&session);
    assert_eq!(events.len(), 2, "a longer transcript invalidates the cache");
    assert_eq!(events[1].kind, EventKind::Model);
    assert_eq!(events[1].seq, 1);

    let after = cache.since(&session, Some(0));
    assert_eq!(after.len(), 1);
    assert_eq!(after[0].seq, 1);

    fixture.write(
        "demo",
        "log/tasks/index.jsonl",
        "{\"id\":4,\"event\":\"start\",\"kind\":\"shell\"}\n",
    );
    assert_eq!(cache.events(&session).len(), 3, "a new ledger invalidates the cache");
}

/// The host's own record of what ran is part of the timeline: a person should be able to see
/// the commands, not only what the model said it ran.
#[test]
fn the_exec_record_appears_in_the_timeline() {
    let fixture = Fixture::new("exec-timeline");
    let dir = fixture.session_dir("s");
    std::fs::write(
        dir.join("exec.jsonl"),
        concat!(
            "{\"ts\":1700000000,\"seq\":1,\"kind\":\"exec\",\"shell\":\"make -j4\",",
            "\"workdir\":\"/work\",\"exit\":0,\"duration_ms\":1200,\"truncated\":false,",
            "\"stopped_early\":false,\"prev\":\"00\",\"hash\":\"11\"}\n",
            "{\"ts\":1700000001,\"seq\":2,\"kind\":\"background\",\"shell\":\"tail -f log\",",
            "\"workdir\":\"/work\",\"exit\":null,\"duration_ms\":0,\"truncated\":false,",
            "\"stopped_early\":false,\"prev\":\"11\",\"hash\":\"22\"}\n"
        ),
    )
    .expect("write the exec record");

    let session = Session::open(&dir).expect("open");
    let events = session.timeline(None);
    let commands: Vec<&str> = events
        .iter()
        .filter(|event| event.detail.starts_with("$ "))
        .map(|event| event.detail.as_str())
        .collect();
    assert_eq!(
        commands,
        vec!["$ make -j4 → exit 0, 1200 ms", "$ tail -f log → started in the background"],
        "the host's record is in the timeline"
    );
    // A command records when it ran; the transcript and the task ledger do not.
    let at: Vec<Option<&str>> = events
        .iter()
        .filter(|event| event.detail.starts_with("$ "))
        .map(|event| event.at.as_deref())
        .collect();
    assert_eq!(at, vec![Some("epoch:1700000000"), Some("epoch:1700000001")]);
}

#[test]
fn a_record_names_the_harness_and_its_bytes() {
    let _lock = env_lock();
    let fixture = Fixture::new("meta-harness");
    fixture.write(
        "h",
        "meta.json",
        r#"{"session":"h","task":"split it","harness":"plan","component_sha256":"deadbeef"}"#,
    );
    let session = Session::open(&fixture.session_dir("h")).unwrap();
    let meta = session.meta();
    assert_eq!(meta.harness.as_deref(), Some("plan"));
    assert_eq!(meta.component_sha256.as_deref(), Some("deadbeef"));

    // A record written before harnesses existed reads as "unknown loop", not an error.
    fixture.write("old", "meta.json", r#"{"session":"old","task":"t"}"#);
    let old = Session::open(&fixture.session_dir("old")).unwrap();
    assert_eq!(old.meta().harness, None);
    assert_eq!(old.meta().component_sha256, None);
}

#[test]
fn tasks_merge_start_and_end_and_keep_the_loop_that_ran_each_one() {
    let _lock = env_lock();
    let fixture = Fixture::new("tasks");
    fixture.write(
        "t",
        "log/tasks/index.jsonl",
        concat!(
            r#"{"id":1,"event":"start","kind":"agent","at":"agents/agent-1","harness":"plan"}"#,
            "\n",
            r#"{"id":1,"event":"end","kind":"agent","at":"agents/agent-1","state":"done","output":"planned"}"#,
            "\n",
            r#"{"id":2,"event":"start","kind":"shell","at":"log/tasks/2.out"}"#,
            "\n",
            r#"{"id":3,"event":"start","kind":"agent","at":"agents/agent-3","harness":"minimal"}"#,
            "\n",
        ),
    );
    let session = Session::open(&fixture.session_dir("t")).unwrap();
    let tasks = session.tasks();
    assert_eq!(tasks.len(), 3, "one row per id, not one per ledger line");
    assert_eq!(tasks[0].id, 1);
    assert_eq!(tasks[0].kind, "agent");
    assert_eq!(tasks[0].harness.as_deref(), Some("plan"));
    assert_eq!(tasks[0].state, "done");
    assert_eq!(tasks[0].output.as_deref(), Some("planned"));
    assert_eq!(tasks[1].kind, "shell");
    assert_eq!(tasks[1].harness, None, "a shell task has no loop of its own");
    assert_eq!(tasks[1].state, "running", "start with no end is still running");
    assert_eq!(tasks[2].harness.as_deref(), Some("minimal"));
}

#[test]
fn a_missing_ledger_is_an_empty_task_list() {
    let _lock = env_lock();
    let fixture = Fixture::new("tasks-missing");
    let session = Session::open(&fixture.session_dir("n")).unwrap();
    assert!(session.tasks().is_empty());
}
