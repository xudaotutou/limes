//! Host-owned durable facts for a session.
//!
//! The transcript is the model's memory: it may rewrite it. The journal is the host's
//! record of what the runtime actually started and finished. It is deliberately append-only
//! and hash-chained, so accidental edits and after-the-fact changes are visible. A hostile
//! model with the same uid can still forge bytes; as with `exec.jsonl`, accountability needs
//! the execution boundary, not a stronger local file.
//!
//! This module records facts. It does not choose a next action, retry a tool or compact a
//! transcript. A resumed model reads the facts and decides.

use std::collections::BTreeSet;
use std::fs::{self, OpenOptions};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};

use crate::exec_log::{sha256_hex, GENESIS};

/// The durable journal, next to `exec.jsonl` in the session directory.
pub const JOURNAL_FILE: &str = "journal.jsonl";

/// Schema version carried by every line this host appends. A line without `v` reads as 1, so
/// journals written before the field existed keep parsing; the hash chain covers the raw
/// bytes, so old and new lines verify with the same scheme.
pub const JOURNAL_SCHEMA_VERSION: u64 = 1;

static CALL_COUNTER: AtomicU64 = AtomicU64::new(0);

/// A unique call id. Time makes it sortable; the counter makes ids in one process unique.
pub fn new_call_id(prefix: &str) -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let n = CALL_COUNTER.fetch_add(1, Ordering::Relaxed);
    format!("{prefix}-{nanos:x}-{n:x}")
}

/// The append-only journal for one session.
#[derive(Debug)]
pub struct Journal {
    path: PathBuf,
    prev: Mutex<String>,
    seq: Mutex<u64>,
}

impl Journal {
    pub fn path_for(session: &Path) -> PathBuf {
        match std::env::var_os("LIMES_JOURNAL") {
            Some(path) if !path.is_empty() => {
                let path = PathBuf::from(path);
                if path.is_absolute() {
                    path
                } else {
                    session.join(path)
                }
            }
            _ => session.join(JOURNAL_FILE),
        }
    }

    /// Open (or continue) the journal for a session.
    pub fn for_session(session: &Path) -> Self {
        let path = Self::path_for(session);
        if let Some(parent) = path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        let (prev, seq) = last_line(&path)
            .map(|(prev, seq)| (prev, seq))
            .unwrap_or_else(|| (GENESIS.to_string(), 0));
        Self {
            path,
            prev: Mutex::new(prev),
            seq: Mutex::new(seq),
        }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Append one event. Returns the line hash when written.
    ///
    /// A failed append is loud but does not stop the agent; a session that cannot record its
    /// facts should still be able to finish, and the operator sees the gap.
    pub fn append(&self, kind: &str, data: Value) -> Option<String> {
        let mut prev = self.prev.lock().unwrap_or_else(|e| e.into_inner());
        let mut seq = self.seq.lock().unwrap_or_else(|e| e.into_inner());
        let next = *seq + 1;
        let ts = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let body = json!({
            "ts": ts,
            "seq": next,
            "kind": kind,
            "data": data,
            "v": JOURNAL_SCHEMA_VERSION,
            "prev": prev.clone(),
        })
        .to_string();
        let hash = sha256_hex(&body);
        let line = format!("{},\"hash\":\"{hash}\"}}\n", &body[..body.len() - 1]);
        match OpenOptions::new()
            .create(true)
            .append(true)
            .open(&self.path)
            .and_then(|mut file| {
                file.write_all(line.as_bytes())?;
                file.sync_data()
            }) {
            Ok(()) => {
                *seq = next;
                *prev = hash.clone();
                Some(hash)
            }
            Err(error) => {
                eprintln!(
                    "limes: could not append to the journal {}: {error}",
                    self.path.display()
                );
                None
            }
        }
    }
}

/// Read all well-formed journal records. Malformed/truncated lines are skipped: a crashed
/// process may leave a torn tail, and the reader must not turn that into a session failure.
pub fn read(session: &Path) -> Vec<Value> {
    let path = Journal::path_for(session);
    let Ok(file) = fs::File::open(&path) else {
        return Vec::new();
    };
    BufReader::new(file)
        .lines()
        .filter_map(|line| line.ok())
        .filter_map(|line| serde_json::from_str::<Value>(&line).ok())
        .collect()
}

fn last_line(path: &Path) -> Option<(String, u64)> {
    let file = fs::File::open(path).ok()?;
    let mut last = None;
    for line in BufReader::new(file).lines().map_while(Result::ok) {
        if let Ok(value) = serde_json::from_str::<Value>(&line) {
            if let (Some(hash), Some(seq)) = (
                value.get("hash").and_then(Value::as_str),
                value.get("seq").and_then(Value::as_u64),
            ) {
                last = Some((hash.to_string(), seq));
            }
        }
    }
    last
}

fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn data_str<'a>(event: &'a Value, key: &str) -> &'a str {
    event
        .get("data")
        .and_then(|data| data.get(key))
        .and_then(Value::as_str)
        .unwrap_or("")
}

fn event_kind(event: &Value) -> &str {
    event.get("kind").and_then(Value::as_str).unwrap_or("")
}

/// The schema version of one event. A line written before the field existed is version 1.
pub fn event_version(event: &Value) -> u64 {
    event.get("v").and_then(Value::as_u64).unwrap_or(1)
}

fn event_call_id(event: &Value) -> Option<&str> {
    event
        .get("data")
        .and_then(|data| data.get("call_id"))
        .and_then(Value::as_str)
}

fn event_task_id(event: &Value) -> Option<u64> {
    event
        .get("data")
        .and_then(|data| data.get("task_id"))
        .and_then(Value::as_u64)
}

fn event_label(event: &Value) -> Option<&str> {
    event
        .get("data")
        .and_then(|data| data.get("label"))
        .and_then(Value::as_str)
}

/// One started operation whose call id has no matching finished record.
struct UnresolvedStart<'a> {
    kind: &'a str,
    call_id: &'a str,
    task_id: Option<u64>,
    label: Option<&'a str>,
}

/// Every started operation whose call id has no matching finished record, in event order.
///
/// An operation is resolved when a `*.finished` event carries its `call_id`, or, for a
/// `task.*` event, when a `task.finished` event carries its `task_id`: `task.finished` is
/// keyed by the task, not the spawn call, so task id is the durable link between the two.
fn unresolved_started(events: &[Value]) -> Vec<UnresolvedStart<'_>> {
    let mut finished_calls = BTreeSet::new();
    let mut finished_tasks = BTreeSet::new();
    for event in events {
        if event_kind(event).ends_with(".finished") {
            if let Some(call) = event_call_id(event) {
                finished_calls.insert(call.to_string());
            }
        }
        if event_kind(event) == "task.finished" {
            if let Some(task) = event_task_id(event) {
                finished_tasks.insert(task);
            }
        }
    }
    let mut unknown = Vec::new();
    for event in events {
        let kind = event_kind(event);
        if !kind.ends_with(".started") {
            continue;
        }
        let Some(call) = event_call_id(event) else {
            continue;
        };
        let resolved = finished_calls.contains(call)
            || (kind.starts_with("task.")
                && event_task_id(event).is_some_and(|task| finished_tasks.contains(&task)));
        if !resolved {
            unknown.push(UnresolvedStart {
                kind,
                call_id: call,
                task_id: event_task_id(event),
                label: event_label(event),
            });
        }
    }
    unknown
}

/// The recovery-start facts a checkpoint carries: what was unresolved or still waited on at
/// the moment the snapshot was written. A pure derivation over the journal; it states facts
/// and decides nothing.
struct CheckpointFacts {
    resume_count: usize,
    pending_calls: Vec<Value>,
    waiting_tasks: Vec<u64>,
}

fn checkpoint_facts(events: &[Value]) -> CheckpointFacts {
    let resume_count = events
        .iter()
        .filter(|event| event_kind(event) == "session.resumed")
        .count();
    let pending_calls = unresolved_started(events)
        .into_iter()
        .map(|start| {
            let mut call = json!({"kind": start.kind, "call_id": start.call_id});
            if let Some(task_id) = start.task_id {
                call["task_id"] = json!(task_id);
            }
            if let Some(label) = start.label {
                call["label"] = Value::String(label.chars().take(200).collect());
            }
            call
        })
        .collect();
    let finished_tasks: BTreeSet<u64> = events
        .iter()
        .filter(|event| event_kind(event) == "task.finished")
        .filter_map(event_task_id)
        .collect();
    let waiting_tasks: Vec<u64> = events
        .iter()
        .filter(|event| event_kind(event) == "task.wait" && data_str(event, "state") == "running")
        .filter_map(event_task_id)
        .filter(|task| !finished_tasks.contains(task))
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect();
    CheckpointFacts {
        resume_count,
        pending_calls,
        waiting_tasks,
    }
}

/// The pending/waiting counts carried by a checkpoint, or `None` for an older checkpoint
/// written before those facts existed. Both keys are written together, so both are required.
fn checkpoint_counts(checkpoint: &Value) -> Option<(usize, usize)> {
    let pending = checkpoint.get("pendingCalls")?.as_array()?.len();
    let waiting = checkpoint.get("waitingTasks")?.as_array()?.len();
    Some((pending, waiting))
}

/// Build a factual recovery briefing from the journal. It is not a plan and does not choose
/// a next action; it only tells the model what the host recorded.
pub fn recovery_briefing(session: &Path, task: &str) -> Result<String, String> {
    let events = read(session);
    if events.is_empty() {
        return Err(
            "no journal exists for this session; there is nothing durable to resume".to_string(),
        );
    }
    recovery_briefing_from_events(session, &events, task, None)
}

/// The prompt for an explicit `--resume <task>`: the factual recovery briefing plus the new
/// task. The new task is what this run is for; the briefing is context only and decides
/// nothing. A session with no journal is not an error here: the absence of durable facts is
/// stated and the new task runs, so continuing a pre-journal (legacy) session works without
/// pretending there is a briefing. A bare `--resume` with no task keeps `recovery_briefing`'s
/// error for that case.
pub fn recovery_briefing_with_task(
    session: &Path,
    fallback_original_task: &str,
    new_task: &str,
) -> String {
    let new_task = new_task.trim();
    let events = read(session);
    if events.is_empty() {
        let mut out = String::new();
        out.push_str(
            "No durable recovery briefing is available: no journal exists for this session; there is nothing durable to resume. The host has no recorded facts about earlier operations.\n",
        );
        append_new_task(&mut out, new_task);
        return out;
    }
    // The first `session.started` fact records the original task; the session record
    // (`meta.json`) is a display convenience and after an earlier resume may hold a prompt.
    let original =
        journal_original_task(&events).unwrap_or_else(|| fallback_original_task.to_string());
    match recovery_briefing_from_events(session, &events, &original, Some(new_task)) {
        Ok(text) => text,
        Err(reason) => {
            let mut out = String::new();
            out.push_str(&format!(
                "No durable recovery briefing is available: {reason}.\n"
            ));
            append_new_task(&mut out, new_task);
            out
        }
    }
}

/// The task recorded on the first `session.started` fact, when the journal has one.
fn journal_original_task(events: &[Value]) -> Option<String> {
    events
        .iter()
        .find(|event| event_kind(event) == "session.started")
        .and_then(|event| event.get("data"))
        .and_then(|data| data.get("task"))
        .and_then(Value::as_str)
        .map(str::to_string)
}

/// Append the new-task tail shared by `recovery_briefing_with_task`. It states the task and
/// the Freehand boundary as facts; it recommends no action and promises no retry/replay.
fn append_new_task(out: &mut String, new_task: &str) {
    out.push_str("\nNew task from the person:\n");
    out.push_str(new_task);
    out.push_str("\n\nThis run's task is the new task above. The host states facts only; it does not retry, replay or choose what to do.\n");
}

/// Build the briefing body from already-read journal events. `new_task` is `Some` only for
/// `--resume <task>`; its tail is placed before the closing line so the whole prompt ends
/// with the same factual boundary as the bare-resume briefing.
fn recovery_briefing_from_events(
    session: &Path,
    events: &[Value],
    task: &str,
    new_task: Option<&str>,
) -> Result<String, String> {
    let unknown = unresolved_started(events);

    let mut out = String::new();
    out.push_str("Durable recovery briefing.\n\n");
    out.push_str("Original task: ");
    out.push_str(task);
    out.push_str(
        "\n\nThe host journal is the source of facts. It is append-only and hash-chained; ",
    );
    out.push_str("it is not a plan. The transcript and workspace are still yours to inspect; nothing here decides what to do next.\n\n");
    if unknown.is_empty() {
        out.push_str("No started-without-finished operations were found.\n");
    } else {
        out.push_str("Started-without-finished operations (outcome unknown; do not assume failure or success):\n");
        for start in &unknown {
            out.push_str("- ");
            out.push_str(start.kind);
            out.push_str(" [");
            out.push_str(start.call_id);
            out.push(']');
            if let Some(label) = start.label.filter(|label| !label.is_empty()) {
                out.push_str(": ");
                out.push_str(label);
            }
            out.push('\n');
        }
        out.push_str("\nInspect before retrying. There is no automatic retry and no automatic next action.\n");
    }
    let resumes = events
        .iter()
        .filter(|event| event_kind(event) == "session.resumed")
        .count();
    if resumes > 0 {
        out.push_str(&format!(
            "\nThe host has recorded {resumes} resume(s) of this session.\n"
        ));
    }
    let delivered = events
        .iter()
        .filter(|event| event_kind(event) == "human.message")
        .count();
    if delivered > 0 {
        out.push_str(&format!(
            "\nHuman messages recorded as delivered: {delivered}.\n"
        ));
    }
    if let Some(checkpoint) = read_checkpoint(session) {
        out.push_str("\nLatest checkpoint: journalSeq ");
        out.push_str(
            &checkpoint
                .get("journalSeq")
                .and_then(Value::as_u64)
                .unwrap_or(0)
                .to_string(),
        );
        out.push_str(", transcriptSha256 ");
        out.push_str(
            checkpoint
                .get("transcriptSha256")
                .and_then(Value::as_str)
                .unwrap_or(""),
        );
        if let Some((pending, waiting)) = checkpoint_counts(&checkpoint) {
            out.push_str(&format!(
                " (when written: {pending} pending call(s), {waiting} waiting task(s))"
            ));
        }
        match verify_checkpoint(session) {
            Ok(_) => out.push_str("; verified against the transcript and journal"),
            Err(reason) => out.push_str(&format!("; stale ({reason})")),
        }
        out.push('\n');
    }
    out.push_str("\nRecent journal facts (oldest first):\n");
    let start = events.len().saturating_sub(20);
    for event in &events[start..] {
        let kind = event_kind(event);
        out.push_str("- ");
        out.push_str(kind);
        if let Some(call) = event_call_id(event) {
            out.push_str(" [");
            out.push_str(call);
            out.push(']');
        }
        if let Some(status) = event
            .get("data")
            .and_then(|data| data.get("status"))
            .and_then(Value::as_str)
        {
            out.push_str(" status=");
            out.push_str(status);
        }
        out.push('\n');
    }
    if let Some(new_task) = new_task {
        append_new_task(&mut out, new_task);
    }
    out.push_str("\nEnd of briefing. Decide what to do next.");
    Ok(out)
}

/// Verify the journal's hash chain and sequence. Read-only; never repairs or rewrites.
pub fn verify(path: &Path) -> Result<String, String> {
    let file =
        fs::File::open(path).map_err(|error| format!("opening {}: {error}", path.display()))?;
    let mut previous = GENESIS.to_string();
    let mut expected_seq = 1u64;
    for (index, line) in BufReader::new(file).lines().enumerate() {
        let line = line.map_err(|error| format!("line {}: {error}", index + 1))?;
        if line.trim().is_empty() {
            continue;
        }
        let marker = line
            .rfind(",\"hash\":\"")
            .ok_or_else(|| format!("line {} has no hash field", index + 1))?;
        let body = format!("{}{}", &line[..marker], "}");
        let hash_start = marker + ",\"hash\":\"".len();
        let hash_end = line[hash_start..]
            .find('"')
            .map(|offset| hash_start + offset)
            .ok_or_else(|| format!("line {} has a malformed hash field", index + 1))?;
        let hash = &line[hash_start..hash_end];
        let expected = sha256_hex(&body);
        if hash != expected {
            return Err(format!("line {}: hash mismatch", index + 1));
        }
        let parsed: Value =
            serde_json::from_str(&line).map_err(|error| format!("line {}: {error}", index + 1))?;
        if parsed.get("prev").and_then(Value::as_str) != Some(previous.as_str()) {
            return Err(format!(
                "line {}: prev does not match the previous hash",
                index + 1
            ));
        }
        if parsed.get("seq").and_then(Value::as_u64) != Some(expected_seq) {
            return Err(format!("line {}: unexpected sequence number", index + 1));
        }
        previous = hash.to_string();
        expected_seq += 1;
    }
    Ok(format!("journal chain ok ({expected_seq} records)"))
}

/// Write a checkpoint snapshot at a turn boundary. This records the journal position and the
/// model-owned transcript digest; it never edits either one.
pub fn write_checkpoint(session: &Path, task: &str) -> Result<(), String> {
    write_checkpoint_with(session, task, json!({}))
}

/// Write a checkpoint with additional host facts (turns, cost, budget, inbox offset,
/// workspace, task-index digest). The extra object is data, never a decision. Every
/// checkpoint also carries the recovery-start facts derived from the journal (`resumeCount`,
/// `pendingCalls`, `waitingTasks`); `extra` is applied after them.
pub fn write_checkpoint_with(session: &Path, task: &str, extra: Value) -> Result<(), String> {
    let events = read(session);
    let journal_seq = events
        .last()
        .and_then(|event| event.get("seq"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let transcript_path = session.join("memory/transcript.json");
    let transcript = fs::read_to_string(&transcript_path).unwrap_or_default();
    let facts = checkpoint_facts(&events);
    let mut checkpoint = json!({
        "journalSeq": journal_seq,
        "transcriptSha256": sha256_hex(&transcript),
        "transcriptBytes": transcript.len(),
        "task": task.chars().take(4096).collect::<String>(),
        "writtenAt": now_secs(),
        "resumeCount": facts.resume_count,
        "pendingCalls": facts.pending_calls,
        "waitingTasks": facts.waiting_tasks,
    });
    if let Some(extra) = extra.as_object() {
        for (key, value) in extra {
            checkpoint[key] = value.clone();
        }
    }
    let task_index = session.join("log/tasks/index.jsonl");
    if let Ok(bytes) = fs::read(&task_index) {
        checkpoint["taskIndexSha256"] = Value::String(sha256_hex(&String::from_utf8_lossy(&bytes)));
    }
    let dir = session.join("checkpoints");
    fs::create_dir_all(&dir).map_err(|error| format!("creating {}: {error}", dir.display()))?;
    let path = dir.join("latest.json");
    let tmp = dir.join("latest.tmp");
    let bytes = serde_json::to_vec_pretty(&checkpoint)
        .map_err(|error| format!("encoding checkpoint: {error}"))?;
    fs::write(&tmp, bytes).map_err(|error| format!("writing {}: {error}", tmp.display()))?;
    fs::rename(&tmp, &path).map_err(|error| format!("installing {}: {error}", path.display()))?;
    Ok(())
}

/// Read the latest checkpoint, if present.
pub fn read_checkpoint(session: &Path) -> Option<Value> {
    let path = session.join("checkpoints/latest.json");
    fs::read_to_string(path)
        .ok()
        .and_then(|text| serde_json::from_str(&text).ok())
}

/// A deterministic summary of the facts in a session's journal.
///
/// This is a read model over `read` and `read_checkpoint`: it counts what the host recorded
/// and prints it in a fixed order. It is not a plan and does not choose a next action; the
/// model reads the facts and decides. An empty/missing journal is an error, like the
/// recovery briefing.
pub fn summary(session: &Path) -> Result<String, String> {
    let events = read(session);
    if events.is_empty() {
        return Err(
            "no journal exists for this session; there is nothing to summarize".to_string(),
        );
    }

    let first_seq = events
        .first()
        .and_then(|event| event.get("seq"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let last_seq = events
        .iter()
        .rev()
        .find_map(|event| event.get("seq").and_then(Value::as_u64))
        .unwrap_or(0);

    let mut kinds: std::collections::BTreeMap<&str, usize> = std::collections::BTreeMap::new();
    for event in &events {
        *kinds.entry(event_kind(event)).or_insert(0) += 1;
    }

    let unknown = unresolved_started(&events);

    let mut waits = 0usize;
    let mut wait_states: std::collections::BTreeMap<&str, usize> =
        std::collections::BTreeMap::new();
    for event in &events {
        if event_kind(event) == "task.wait" {
            waits += 1;
            let state = data_str(event, "state");
            *wait_states.entry(state).or_insert(0) += 1;
        }
    }

    let mut resumed = 0usize;
    let mut task_requested = 0usize;
    let mut task_started = 0usize;
    let mut task_finished = 0usize;
    for event in &events {
        match event_kind(event) {
            "session.resumed" => resumed += 1,
            "task.requested" => task_requested += 1,
            "task.started" => task_started += 1,
            "task.finished" => task_finished += 1,
            _ => {}
        }
    }

    let mut lines = Vec::new();
    lines.push(format!(
        "journal: {} ({} events, seq {first_seq}..{last_seq})",
        Journal::path_for(session).display(),
        events.len()
    ));
    lines.push(format!("resumed: {resumed}"));
    lines.push("kinds:".to_string());
    for (kind, count) in &kinds {
        lines.push(format!("  {kind} = {count}"));
    }
    lines.push(format!(
        "unknown started-without-finished ({}):",
        unknown.len()
    ));
    for start in &unknown {
        match start.label.filter(|label| !label.is_empty()) {
            Some(label) => lines.push(format!("  {} [{}] {label}", start.kind, start.call_id)),
            None => lines.push(format!("  {} [{}]", start.kind, start.call_id)),
        }
    }
    let mut wait_line = format!("waits: {waits} (");
    for (index, state) in ["running", "done", "cancelled", "failed", "error"]
        .iter()
        .enumerate()
    {
        if index > 0 {
            wait_line.push(' ');
        }
        let count = wait_states.get(state).copied().unwrap_or(0);
        wait_line.push_str(&format!("{state}={count}"));
    }
    wait_line.push(')');
    lines.push(wait_line);
    lines.push(format!(
        "tasks: requested={task_requested} started={task_started} finished={task_finished}"
    ));
    match read_checkpoint(session) {
        Some(checkpoint) => {
            let journal_seq = checkpoint
                .get("journalSeq")
                .and_then(Value::as_u64)
                .unwrap_or(0);
            let transcript_sha = checkpoint
                .get("transcriptSha256")
                .and_then(Value::as_str)
                .unwrap_or("");
            let mut line = format!(
                "last checkpoint: journalSeq {journal_seq}, transcriptSha256 {transcript_sha}"
            );
            if let Some((pending, waiting)) = checkpoint_counts(&checkpoint) {
                line.push_str(&format!(", pendingCalls {pending}, waitingTasks {waiting}"));
            }
            lines.push(line);
        }
        None => lines.push("last checkpoint: none".to_string()),
    }
    Ok(lines.join("\n"))
}

/// Verify that the checkpoint's transcript digest still matches and its journal position is
/// not ahead of the durable journal. A stale checkpoint is reported, never repaired silently.
pub fn verify_checkpoint(session: &Path) -> Result<String, String> {
    let checkpoint = read_checkpoint(session).ok_or_else(|| "no checkpoint exists".to_string())?;
    let expected = checkpoint
        .get("transcriptSha256")
        .and_then(Value::as_str)
        .ok_or_else(|| "checkpoint has no transcriptSha256".to_string())?;
    let transcript = fs::read_to_string(session.join("memory/transcript.json")).unwrap_or_default();
    let actual = sha256_hex(&transcript);
    if actual != expected {
        return Err("checkpoint transcript digest is stale".to_string());
    }
    let checkpoint_seq = checkpoint
        .get("journalSeq")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let journal_seq = read(session)
        .last()
        .and_then(|event| event.get("seq"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    if checkpoint_seq > journal_seq {
        return Err("checkpoint points past the durable journal".to_string());
    }
    Ok(format!(
        "checkpoint ok (journalSeq {checkpoint_seq}, transcript {actual})"
    ))
}

/// Where a resumed run should continue reading the human inbox.
///
/// A checkpoint is only trusted when [`verify_checkpoint`] accepts it. A stale or absent
/// checkpoint reads the inbox from byte 0: at-least-once delivery would rather repeat a
/// message than lose one.
pub fn resume_inbox_offset(session: &Path) -> u64 {
    if verify_checkpoint(session).is_err() {
        return 0;
    }
    read_checkpoint(session)
        .and_then(|checkpoint| checkpoint.get("inboxOffset").and_then(Value::as_u64))
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_session(name: &str) -> PathBuf {
        let path = std::env::temp_dir().join(format!(
            "limes-journal-{name}-{}-{}",
            std::process::id(),
            CALL_COUNTER.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).unwrap();
        path
    }

    #[test]
    fn journal_is_chained_and_resume_briefing_marks_unknown() {
        let session = temp_session("briefing");
        let journal = Journal::for_session(&session);
        journal.append("session.started", json!({"task": "do the thing"}));
        journal.append(
            "command.started",
            json!({"call_id": "cmd-1", "label": "make test"}),
        );
        journal.append(
            "command.finished",
            json!({"call_id": "cmd-1", "status": "succeeded"}),
        );
        journal.append("llm.started", json!({"call_id": "llm-1"}));
        assert!(
            verify(journal.path()).is_ok(),
            "{:?}",
            verify(journal.path())
        );
        let briefing = recovery_briefing(&session, "do the thing").unwrap();
        assert!(briefing.contains("llm-1"), "{briefing}");
        assert!(briefing.contains("outcome unknown"), "{briefing}");
        assert!(briefing.contains("Decide what to do next"), "{briefing}");
        let _ = fs::remove_dir_all(&session);
    }

    #[test]
    fn resume_with_a_new_task_includes_the_briefing_and_the_new_task() {
        let session = temp_session("resume-task");
        let journal = Journal::for_session(&session);
        journal.append("session.started", json!({"task": "original goal"}));
        journal.append(
            "command.started",
            json!({"call_id": "cmd-1", "label": "make deploy"}),
        );
        journal.append("llm.started", json!({"call_id": "llm-1"}));

        // The first `session.started` fact is the original task even when a stale record
        // (for example a previous resume prompt in meta.json) is passed as the fallback.
        let prompt = recovery_briefing_with_task(
            &session,
            "stale session-record prompt",
            "  now finish the report  ",
        );
        assert!(prompt.contains("Durable recovery briefing."), "{prompt}");
        assert!(prompt.contains("Original task: original goal"), "{prompt}");
        assert!(!prompt.contains("stale session-record prompt"), "{prompt}");
        assert!(prompt.contains("cmd-1"), "{prompt}");
        assert!(prompt.contains("llm-1"), "{prompt}");
        assert!(prompt.contains("outcome unknown"), "{prompt}");
        assert!(
            prompt.contains("New task from the person:\nnow finish the report\n"),
            "{prompt}"
        );
        let briefing_at = prompt.find("Durable recovery briefing.").unwrap();
        let unknown_at = prompt.find("outcome unknown").unwrap();
        let new_task_at = prompt.find("New task from the person:").unwrap();
        let end_at = prompt.find("End of briefing.").unwrap();
        assert!(briefing_at < unknown_at && unknown_at < new_task_at && new_task_at < end_at);
        let lower = prompt.to_lowercase();
        for word in ["should", "recommend", "safe to retry"] {
            assert!(!lower.contains(word), "{word} in {prompt}");
        }
        let _ = fs::remove_dir_all(&session);
    }

    #[test]
    fn resume_with_a_new_task_states_a_missing_journal_and_still_runs_the_task() {
        let session = temp_session("resume-task-no-journal");
        let prompt = recovery_briefing_with_task(&session, "legacy task", "new task");
        assert!(
            prompt.contains("No durable recovery briefing is available"),
            "{prompt}"
        );
        assert!(
            prompt.contains("no journal exists for this session"),
            "{prompt}"
        );
        assert!(
            prompt.contains("New task from the person:\nnew task\n"),
            "{prompt}"
        );
        assert!(!prompt.contains("Durable recovery briefing."), "{prompt}");
        let lower = prompt.to_lowercase();
        for word in ["should", "recommend", "safe to retry"] {
            assert!(!lower.contains(word), "{word} in {prompt}");
        }
        // A bare `--resume` (no new task) keeps refusing a session with no journal.
        let error = recovery_briefing(&session, "legacy task").unwrap_err();
        assert!(error.contains("no journal exists"), "{error}");
        let _ = fs::remove_dir_all(&session);
    }

    #[test]
    fn a_torn_tail_is_ignored_for_reads_but_breaks_verification() {
        let session = temp_session("torn");
        let journal = Journal::for_session(&session);
        journal.append("session.started", json!({"task": "x"}));
        let mut text = fs::read_to_string(journal.path()).unwrap();
        text.push_str("{\"broken\":");
        fs::write(journal.path(), text).unwrap();
        assert_eq!(read(&session).len(), 1);
        assert!(verify(journal.path()).is_err());
        let _ = fs::remove_dir_all(&session);
    }

    #[test]
    fn checkpoint_captures_the_transcript_and_detects_staleness() {
        let session = temp_session("checkpoint");
        fs::create_dir_all(session.join("memory")).unwrap();
        fs::write(session.join("memory/transcript.json"), "[]").unwrap();
        let journal = Journal::for_session(&session);
        journal.append("session.started", json!({"task": "x"}));
        write_checkpoint(&session, "x").unwrap();
        assert!(verify_checkpoint(&session).is_ok());
        fs::write(
            session.join("memory/transcript.json"),
            "[{\"role\":\"user\"}]",
        )
        .unwrap();
        let error = verify_checkpoint(&session).unwrap_err();
        assert!(error.contains("stale"), "{error}");
        let _ = fs::remove_dir_all(&session);
    }

    #[test]
    fn appended_lines_carry_the_schema_version() {
        let session = temp_session("version");
        let journal = Journal::for_session(&session);
        journal.append("session.started", json!({"task": "x"}));
        let text = fs::read_to_string(journal.path()).unwrap();
        assert!(text.contains("\"v\":1"), "{text}");
        let events = read(&session);
        assert_eq!(events.len(), 1);
        assert_eq!(event_version(&events[0]), JOURNAL_SCHEMA_VERSION);
        assert!(
            verify(journal.path()).is_ok(),
            "{:?}",
            verify(journal.path())
        );
        let _ = fs::remove_dir_all(&session);
    }

    #[test]
    fn an_old_line_without_v_still_verifies_and_reads_as_version_1() {
        let session = temp_session("legacy");
        let path = Journal::path_for(&session);
        let body = json!({
            "ts": 1,
            "seq": 1,
            "kind": "session.started",
            "data": {"task": "legacy"},
            "prev": GENESIS,
        })
        .to_string();
        let hash = sha256_hex(&body);
        let line = format!("{},\"hash\":\"{hash}\"}}\n", &body[..body.len() - 1]);
        fs::write(&path, line).unwrap();
        let events = read(&session);
        assert_eq!(events.len(), 1);
        assert!(events[0].get("v").is_none(), "{:?}", events[0]);
        assert_eq!(event_version(&events[0]), 1);
        assert!(verify(&path).is_ok(), "{:?}", verify(&path));

        // Appending to a legacy journal keeps the chain valid across both formats.
        let journal = Journal::for_session(&session);
        journal.append("session.resumed", json!({"resume_count": 1}));
        assert!(verify(&path).is_ok(), "{:?}", verify(&path));
        let _ = fs::remove_dir_all(&session);
    }

    #[test]
    fn the_briefing_states_the_resume_count_without_advice() {
        let session = temp_session("resumes");
        let journal = Journal::for_session(&session);
        journal.append("session.started", json!({"task": "x"}));
        journal.append("session.resumed", json!({"resume_count": 1}));
        journal.append("session.resumed", json!({"resume_count": 2}));
        let briefing = recovery_briefing(&session, "x").unwrap();
        assert!(
            briefing.contains("The host has recorded 2 resume(s) of this session."),
            "{briefing}"
        );
        let lower = briefing.to_lowercase();
        for word in ["should", "recommend", "retry now"] {
            assert!(!lower.contains(word), "{word} in {briefing}");
        }
        let _ = fs::remove_dir_all(&session);
    }

    #[test]
    fn the_summary_counts_facts_and_lists_unknown_calls_without_advice() {
        let session = temp_session("summary");
        fs::create_dir_all(session.join("memory")).unwrap();
        fs::write(session.join("memory/transcript.json"), "[]").unwrap();
        let journal = Journal::for_session(&session);
        journal.append("session.started", json!({"task": "x"}));
        journal.append("session.resumed", json!({"resume_count": 1}));
        journal.append(
            "command.started",
            json!({"call_id": "cmd-1", "label": "make test"}),
        );
        journal.append(
            "command.finished",
            json!({"call_id": "cmd-1", "status": "succeeded"}),
        );
        journal.append(
            "command.started",
            json!({"call_id": "cmd-2", "label": "make lint"}),
        );
        journal.append("llm.started", json!({"call_id": "llm-1"}));
        journal.append(
            "task.requested",
            json!({"call_id": "task-1", "kind": "shell", "label": "sleep"}),
        );
        journal.append(
            "task.started",
            json!({"call_id": "task-1", "task_id": 7, "kind": "shell", "at": 1}),
        );
        journal.append(
            "task.wait",
            json!({"call_id": "wait-1", "task_id": 7, "timeout_s": 30, "waited_ms": 5, "state": "done"}),
        );
        journal.append(
            "task.wait",
            json!({"call_id": "wait-2", "task_id": 7, "timeout_s": 30, "waited_ms": 5, "state": "running"}),
        );
        journal.append(
            "task.finished",
            json!({"task_id": 7, "status": "succeeded"}),
        );
        write_checkpoint(&session, "x").unwrap();

        let expected = format!(
            "journal: {} (11 events, seq 1..11)
resumed: 1
kinds:
  command.finished = 1
  command.started = 2
  llm.started = 1
  session.resumed = 1
  session.started = 1
  task.finished = 1
  task.requested = 1
  task.started = 1
  task.wait = 2
unknown started-without-finished (2):
  command.started [cmd-2] make lint
  llm.started [llm-1]
waits: 2 (running=1 done=1 cancelled=0 failed=0 error=0)
tasks: requested=1 started=1 finished=1
last checkpoint: journalSeq 11, transcriptSha256 {}, pendingCalls 2, waitingTasks 0",
            Journal::path_for(&session).display(),
            sha256_hex("[]")
        );
        let text = summary(&session).unwrap();
        assert_eq!(text, expected);
        let lower = text.to_lowercase();
        for word in ["should", "recommend", "retry", "next"] {
            assert!(!lower.contains(word), "{word} in {text}");
        }
        let _ = fs::remove_dir_all(&session);
    }

    #[test]
    fn the_summary_reports_no_checkpoint_when_absent() {
        let session = temp_session("summary-no-checkpoint");
        let journal = Journal::for_session(&session);
        journal.append("session.started", json!({"task": "x"}));
        let text = summary(&session).unwrap();
        assert!(text.contains("last checkpoint: none"), "{text}");
        let _ = fs::remove_dir_all(&session);
    }

    #[test]
    fn the_summary_refuses_an_empty_journal() {
        let session = temp_session("summary-empty");
        let error = summary(&session).unwrap_err();
        assert!(error.contains("no journal exists"), "{error}");
        let _ = fs::remove_dir_all(&session);
    }

    #[test]
    fn a_finished_task_resolves_its_started_call_in_the_briefing_and_summary() {
        let session = temp_session("task-pairing");
        let journal = Journal::for_session(&session);
        journal.append("session.started", json!({"task": "x"}));
        journal.append(
            "task.requested",
            json!({"call_id": "task-1", "kind": "shell", "label": "done"}),
        );
        journal.append(
            "task.started",
            json!({"call_id": "task-1", "task_id": 1, "kind": "shell", "at": 1}),
        );
        journal.append(
            "task.finished",
            json!({"task_id": 1, "status": "succeeded"}),
        );

        let briefing = recovery_briefing(&session, "x").unwrap();
        assert!(
            briefing.contains("No started-without-finished operations were found."),
            "{briefing}"
        );
        // Only the unknown section is asserted: the recent-facts tail lists every call.
        let unknown_section = briefing
            .split("Recent journal facts")
            .next()
            .unwrap_or_default();
        assert!(!unknown_section.contains("task-1"), "{briefing}");
        assert!(
            !unknown_section.contains("Inspect before retrying"),
            "{briefing}"
        );
        // "retry"/"next" are pre-existing briefing prose ("Decide what to do next"); the
        // journal facts themselves carry no recommendation.
        let lower = briefing.to_lowercase();
        for word in ["should", "recommend"] {
            assert!(!lower.contains(word), "{word} in {briefing}");
        }

        let text = summary(&session).unwrap();
        assert!(
            text.contains("unknown started-without-finished (0):"),
            "{text}"
        );
        assert!(!text.contains("[task-1]"), "{text}");
        let lower = text.to_lowercase();
        for word in ["should", "recommend", "retry", "next"] {
            assert!(!lower.contains(word), "{word} in {text}");
        }

        // An unfinished task is still reported by its call id.
        journal.append(
            "task.started",
            json!({"call_id": "task-2", "task_id": 2, "kind": "shell", "at": 1}),
        );
        let briefing = recovery_briefing(&session, "x").unwrap();
        let unknown_section = briefing
            .split("Recent journal facts")
            .next()
            .unwrap_or_default();
        assert!(unknown_section.contains("task-2"), "{briefing}");
        let text = summary(&session).unwrap();
        assert!(text.contains("task.started [task-2]"), "{text}");
        let _ = fs::remove_dir_all(&session);
    }

    #[test]
    fn checkpoint_carries_recovery_start_facts_from_the_journal() {
        let session = temp_session("checkpoint-facts");
        fs::create_dir_all(session.join("memory")).unwrap();
        fs::write(session.join("memory/transcript.json"), "[]").unwrap();
        let journal = Journal::for_session(&session);
        journal.append("session.resumed", json!({"resume_count": 1}));
        journal.append(
            "command.started",
            json!({"call_id": "cmd-1", "label": "make test"}),
        );
        journal.append(
            "task.started",
            json!({"call_id": "task-1", "task_id": 1, "kind": "shell", "at": 1}),
        );
        journal.append(
            "task.wait",
            json!({"call_id": "wait-1", "task_id": 1, "timeout_s": 1, "waited_ms": 5, "state": "running"}),
        );
        journal.append(
            "task.finished",
            json!({"task_id": 1, "status": "succeeded"}),
        );
        journal.append(
            "task.started",
            json!({"call_id": "task-2", "task_id": 2, "kind": "shell", "at": 2}),
        );
        journal.append(
            "task.wait",
            json!({"call_id": "wait-2", "task_id": 2, "timeout_s": 1, "waited_ms": 5, "state": "running"}),
        );
        let long_label = "x".repeat(250);
        journal.append(
            "command.started",
            json!({"call_id": "cmd-long", "label": long_label}),
        );
        journal.append(
            "task.started",
            json!({"call_id": "task-3", "task_id": 3, "kind": "shell", "at": 3}),
        );

        write_checkpoint_with(&session, "x", json!({"turns": 3})).unwrap();
        let checkpoint = read_checkpoint(&session).unwrap();
        assert_eq!(checkpoint["resumeCount"], json!(1));
        assert_eq!(
            checkpoint["pendingCalls"],
            json!([
                {"kind": "command.started", "call_id": "cmd-1", "label": "make test"},
                {"kind": "task.started", "call_id": "task-2", "task_id": 2},
                {"kind": "command.started", "call_id": "cmd-long", "label": "x".repeat(200)},
                {"kind": "task.started", "call_id": "task-3", "task_id": 3},
            ])
        );
        // Task 1 was waited on while running, then finished: it is neither pending nor waiting.
        // Task 2 was waited on while running and never finished; task 3 was never waited on.
        assert_eq!(checkpoint["waitingTasks"], json!([2]));
        assert_eq!(checkpoint["turns"], json!(3));
        assert_eq!(checkpoint["journalSeq"], json!(9));

        // `write_checkpoint` (no extra) records the same facts.
        write_checkpoint(&session, "x").unwrap();
        let checkpoint = read_checkpoint(&session).unwrap();
        assert_eq!(checkpoint["resumeCount"], json!(1));
        assert_eq!(checkpoint["pendingCalls"].as_array().map(Vec::len), Some(4));
        assert_eq!(checkpoint["waitingTasks"], json!([2]));

        let briefing = recovery_briefing(&session, "x").unwrap();
        let expected_briefing_line = format!(
            "Latest checkpoint: journalSeq 9, transcriptSha256 {} (when written: 4 pending call(s), 1 waiting task(s)); verified against the transcript and journal",
            sha256_hex("[]")
        );
        assert!(briefing.contains(&expected_briefing_line), "{briefing}");
        assert!(!briefing.contains("should"), "{briefing}");

        let text = summary(&session).unwrap();
        let expected_summary_line = format!(
            "last checkpoint: journalSeq 9, transcriptSha256 {}, pendingCalls 4, waitingTasks 1",
            sha256_hex("[]")
        );
        assert!(text.contains(&expected_summary_line), "{text}");
        let _ = fs::remove_dir_all(&session);
    }

    #[test]
    fn an_old_checkpoint_without_recovery_facts_renders_without_them() {
        let session = temp_session("old-checkpoint");
        fs::create_dir_all(session.join("memory")).unwrap();
        fs::write(session.join("memory/transcript.json"), "[]").unwrap();
        let journal = Journal::for_session(&session);
        journal.append("session.started", json!({"task": "x"}));
        let sha = sha256_hex("[]");
        // A checkpoint committed before the recovery-start keys existed.
        let dir = session.join("checkpoints");
        fs::create_dir_all(&dir).unwrap();
        let old = json!({
            "journalSeq": 1,
            "transcriptSha256": sha,
            "transcriptBytes": 2,
            "task": "x",
            "writtenAt": 1,
        });
        fs::write(
            dir.join("latest.json"),
            serde_json::to_string(&old).unwrap(),
        )
        .unwrap();

        let briefing = recovery_briefing(&session, "x").unwrap();
        assert!(
            briefing.contains(&format!(
                "Latest checkpoint: journalSeq 1, transcriptSha256 {sha}; verified against the transcript and journal\n"
            )),
            "{briefing}"
        );
        assert!(!briefing.contains("when written"), "{briefing}");

        let text = summary(&session).unwrap();
        assert!(
            text.ends_with(&format!(
                "last checkpoint: journalSeq 1, transcriptSha256 {sha}"
            )),
            "{text}"
        );
        assert!(!text.contains("pendingCalls"), "{text}");
        assert!(!text.contains("waitingTasks"), "{text}");
        let _ = fs::remove_dir_all(&session);
    }

    #[test]
    fn changing_a_byte_breaks_the_chain() {
        let session = temp_session("tamper");
        let journal = Journal::for_session(&session);
        journal.append(
            "command.started",
            json!({"call_id": "a", "label": "echo a"}),
        );
        journal.append(
            "command.finished",
            json!({"call_id": "a", "status": "succeeded"}),
        );
        let text = fs::read_to_string(journal.path()).unwrap();
        fs::write(journal.path(), text.replace("echo a", "echo b")).unwrap();
        let error = verify(journal.path()).unwrap_err();
        assert!(error.contains("hash mismatch"), "{error}");
        let _ = fs::remove_dir_all(&session);
    }

    #[test]
    fn resume_inbox_offset_trusts_only_a_verified_checkpoint() {
        let session = temp_session("resume-offset");
        fs::create_dir_all(session.join("memory")).unwrap();
        fs::write(session.join("memory/transcript.json"), "[]").unwrap();
        let journal = Journal::for_session(&session);
        journal.append("session.started", json!({"task": "x"}));

        // No checkpoint: there is no verified position to resume from.
        assert_eq!(resume_inbox_offset(&session), 0);

        write_checkpoint_with(&session, "x", json!({"inboxOffset": 42})).unwrap();
        assert!(verify_checkpoint(&session).is_ok());
        assert_eq!(resume_inbox_offset(&session), 42);

        // A verified checkpoint that predates the inbox offset carries no position.
        write_checkpoint(&session, "x").unwrap();
        assert_eq!(resume_inbox_offset(&session), 0);

        // A checkpoint whose transcript digest no longer matches is stale: read from byte 0.
        write_checkpoint_with(&session, "x", json!({"inboxOffset": 42})).unwrap();
        fs::write(
            session.join("memory/transcript.json"),
            "[{\"role\":\"user\"}]",
        )
        .unwrap();
        assert!(verify_checkpoint(&session).is_err());
        assert_eq!(resume_inbox_offset(&session), 0);
        let _ = fs::remove_dir_all(&session);
    }

    #[test]
    fn the_briefing_states_whether_the_checkpoint_verifies() {
        let session = temp_session("checkpoint-verify");
        fs::create_dir_all(session.join("memory")).unwrap();
        fs::write(session.join("memory/transcript.json"), "[]").unwrap();
        let journal = Journal::for_session(&session);
        journal.append("session.started", json!({"task": "x"}));
        write_checkpoint(&session, "x").unwrap();

        let briefing = recovery_briefing(&session, "x").unwrap();
        assert!(
            briefing.contains("; verified against the transcript and journal\n"),
            "{briefing}"
        );

        fs::write(
            session.join("memory/transcript.json"),
            "[{\"role\":\"user\"}]",
        )
        .unwrap();
        let briefing = recovery_briefing(&session, "x").unwrap();
        assert!(
            briefing.contains("; stale (checkpoint transcript digest is stale)\n"),
            "{briefing}"
        );
        let _ = fs::remove_dir_all(&session);
    }

    #[test]
    fn the_briefing_states_the_delivered_human_message_count() {
        let session = temp_session("human-count");
        let journal = Journal::for_session(&session);
        journal.append("session.started", json!({"task": "x"}));
        let before = recovery_briefing(&session, "x").unwrap();
        assert!(
            !before.contains("Human messages recorded as delivered"),
            "{before}"
        );

        journal.append(
            "human.message",
            json!({
                "offset": 27,
                "bytes": 26,
                "sha256": sha256_hex("please keep the old output"),
                "preview": "please keep the old output",
            }),
        );
        journal.append(
            "human.message",
            json!({
                "offset": 45,
                "bytes": 17,
                "sha256": sha256_hex("and keep it short"),
                "preview": "and keep it short",
            }),
        );
        let briefing = recovery_briefing(&session, "x").unwrap();
        assert!(
            briefing.contains("Human messages recorded as delivered: 2."),
            "{briefing}"
        );
        let lower = briefing.to_lowercase();
        for word in ["should", "recommend"] {
            assert!(!lower.contains(word), "{word} in {briefing}");
        }
        let _ = fs::remove_dir_all(&session);
    }
}
