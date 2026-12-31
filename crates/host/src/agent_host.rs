//! Serving the agent component's imports, then letting the guest loop.
//!
//! `work.*` and `complete` are `async func` in WIT, so they are served with
//! `HostWithStore`/concurrent host functions: while a command or a model call is in
//! flight, the host can drive other sessions instead of parking a thread. `memory`
//! and `state` stay synchronous — they are file and arithmetic work and never wait.

use std::collections::{BTreeSet, HashMap};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Duration;
use std::time::Instant;

use anyhow::{anyhow, Result};
use tokio::process::Command;
use wasmtime::component::{Accessor, Component, HasSelf, Linker};
use wasmtime::{Config, Engine, Store};

pub mod bindings {
    wasmtime::component::bindgen!({
        path: "../../kernel/wit-agent",
        world: "limes-agent",
    });
}

use bindings::limes::agent::state::{SettingsSnapshot, UsageSnapshot};
use bindings::limes::agent::work as abi;
use bindings::limes::agent::work::ExecResult;

/// A boxed host-call future.
///
/// `work.*` has a synchronous local branch and an awaiting remote branch; boxing is what lets
/// one function return either without naming the async block's type twice.
type HostFuture<T> = std::pin::Pin<Box<dyn std::future::Future<Output = T> + Send + 'static>>;

pub struct HostState {
    session: PathBuf,
    session_id: String,
    task: String,
    turns: u64,
    workdir: PathBuf,
    mock: Option<MockScript>,

    /// UsageSnapshot scripted for mock runs: (input, output, cached) tokens per turn.
    mock_usage: Option<(u64, u64, u64)>,
    settings: SettingsSnapshot,
    /// One spend ceiling for the whole tree: the root creates it, a sub-agent inherits the
    /// same `Arc` through `Parts`, and every model call in the tree charges it. This is what
    /// `state.usage().cost-micros` reports, so the model sees the tree's spend and not just its own.
    budget: std::sync::Arc<crate::budget::TreeBudget>,
    usage: UsageSnapshot,
    /// Prompt tokens of the most recent call. `usage.input_tokens` is cumulative for cost;
    /// this is what the context window is measured against.
    last_input_tokens: u64,
    /// Background work of both kinds (shell commands and sub-agents). Process-local by
    /// design: a resumed session starts with an empty table, and an old id is an error.
    tasks: Option<std::sync::Arc<crate::tasks::Tasks>>,
    /// The human's write surface: one message per line, drained by `control.recv`.
    inbox: PathBuf,
    /// How far into the inbox this session has read.
    inbox_offset: u64,
    /// What this session actually ran, chained so the record cannot be edited in hindsight.
    /// Written by the host, not the model; see `crate::exec_log` for what that does and does
    /// not prove.
    exec_log: std::sync::Arc<crate::exec_log::ExecLog>,
    /// Durable facts for resume. The journal is host-owned; the transcript remains the
    /// model's memory. `None` for the prompt/version fixture sessions.
    journal: Option<std::sync::Arc<crate::journal::Journal>>,
    /// Task ids whose terminal state has already been journaled in this process. It prevents
    /// repeated polls from appending duplicate terminal facts; a resume starts a fresh set.
    journaled_tasks: std::sync::Arc<std::sync::Mutex<BTreeSet<u32>>>,
    /// Groups with a command in flight, so an interrupt can stop them too.
    inflight: Inflight,
    /// Where `work.execute*` actually runs: this process (`local`) or a remote provider session
    /// (`opensandbox`), chosen once per session from `LIMES_SANDBOX`.
    ///
    /// The trait is a seam, not a decider: it runs commands, reports exit codes and manages
    /// process groups, and decides nothing about the task (ADR 0004 / `sandbox.rs` docs).
    sandbox: std::sync::Arc<dyn crate::sandbox::Sandbox>,
    /// Background **shell** tasks that live in a remote provider, by the WIT id the guest was
    /// given. Empty for `local`, where the task table in `tasks` owns every background task;
    /// agent tasks never leave this process whichever backend runs shell commands. See
    /// [`REMOTE_TASK_BIT`].
    remote_tasks: RemoteTaskMap,
    /// How deep this session sits in the sub-agent tree (0 = the session the user started).
    depth: u32,
    /// When this process started the session, for the elapsed-time footer.
    started: Instant,
    /// Totals from previous runs of the same session: a resume adds to them rather than
    /// resetting the session's record, and the start time never moves.
    carried: crate::sessions::Meta,
}

/// One background command. The host owns the process; the model owns what to do with it.
///
/// The directory the human's write surface lives in, under the session directory by default.
/// A deployment can move it out of the session entirely with `LIMES_HUMAN_DIR`.
const HUMAN_DIR: &str = "human";

/// Candidate wrappers that put a command in its own user+PID namespace.
///
/// The model's commands otherwise share this process's PID namespace, so a broad
/// `pkill -f` can signal the runtime itself (the task text is in its argv). A nested
/// namespace hides this process from the command and kills whatever the command leaves
/// behind when it ends. Measured on AlmaLinux 9 + podman 5.8.2: +1.38 ms per command;
/// the Alpine image already carries the busybox applet, so it costs no package.
///
/// It closes **process visibility** only: the filesystem and the network stay shared.
/// Inside the namespace `id` reports `nobody` (the uid is unmapped there); the underlying
/// identity is still uid 1000, so files are owned as before.
const NAMESPACE_WRAPPERS: &[&[&str]] = &[
    &["busybox", "unshare", "-U", "-p", "-f", "--mount-proc"],
    &["unshare", "-U", "-p", "-f", "--mount-proc"],
];

/// The prefix for one command, or nothing when isolation is off or unavailable.
///
/// Probed once. A host that forbids nested namespaces (a hardened cluster policy, an
/// old kernel) must degrade to the shared namespace: a security improvement that can stop
/// a run is not one.
fn shell_prefix() -> &'static [&'static str] {
    static PREFIX: std::sync::OnceLock<Vec<&'static str>> = std::sync::OnceLock::new();
    PREFIX.get_or_init(|| {
        match std::env::var("LIMES_ISOLATE_COMMANDS").as_deref() {
            Ok("0") | Ok("false") | Ok("off") => return Vec::new(),
            _ => {}
        }
        for candidate in NAMESPACE_WRAPPERS {
            let works = std::process::Command::new(candidate[0])
                .args(&candidate[1..])
                .arg("true")
                .stdin(std::process::Stdio::null())
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .status()
                .map(|status| status.success())
                .unwrap_or(false);
            if works {
                return candidate.to_vec();
            }
        }
        Vec::new()
    })
}

/// What `doctor` reports: whether a command can see this process.
///
/// With `LIMES_LOCAL_SANDBOX=auto|bwrap` the answer follows the wrapper that is actually in
/// use: bwrap gives its own PID namespace only when the probe found one, and `limes doctor`
/// prints the filesystem/mount decision on its own `local-sandbox:` line.
pub fn command_isolation() -> &'static str {
    if let Ok(decision) = crate::bwrap::resolution() {
        if decision.choice == crate::bwrap::Choice::Bwrap {
            return if decision.probes.pidns {
                "own PID namespace"
            } else {
                "shared PID namespace"
            };
        }
    }
    if shell_prefix().is_empty() {
        "shared PID namespace"
    } else {
        "own PID namespace"
    }
}

/// The command that runs `shell` in `workdir`, isolated when the host allows it.
///
/// Three wrappers, chosen once per process from the environment:
///
/// * `LIMES_LOCAL_SANDBOX=bwrap|auto` (task-25, `bwrap.rs`): a fresh mount namespace with a
///   minimal read-only root, the workdir and the session's `memory/` bound read-write at
///   their real paths, and the session root hidden. `auto` falls back to the legacy wrapper
///   when the probes fail; an explicit `bwrap` that cannot run is an error at startup.
/// * `LIMES_ISOLATE_COMMANDS` not off: the legacy `unshare -U -p` wrapper, unchanged.
/// * otherwise: a bare `bash -lc`.
///
/// The wrapper stays the process-group leader (`process_group(0)` is set by each caller), so
/// a deadline still kills the whole group. For bwrap that is verified to be enough even with
/// `--new-session`: the group signal kills bwrap, and `--die-with-parent` kills the command
/// it left in the inner session.
fn shell_command(workdir: &Path, session: &Path, shell: &str) -> Result<Command> {
    if let Some(plan) = crate::bwrap::bwrap_plan(workdir, session)? {
        let mut command = Command::new(plan.binary());
        command
            .args(plan.args())
            .arg("bash")
            .arg("-lc")
            .arg(shell)
            .current_dir(workdir);
        return Ok(command);
    }
    let prefix = shell_prefix();
    let mut command = if prefix.is_empty() {
        Command::new("bash")
    } else {
        let mut wrapped = Command::new(prefix[0]);
        wrapped.args(&prefix[1..]).arg("bash");
        wrapped
    };
    command.arg("-lc").arg(shell).current_dir(workdir);
    Ok(command)
}

/// Where the human writes: `inbox.jsonl`, one message per line, append-only.
///
/// This path is deliberately never handed to a model command. `$LIMES_INBOX` used to name it,
/// which let a command append a line the host then read back as `[human] ...` — an instruction
/// from the model to itself wearing a person's voice. Now the reader knows the path and the
/// writer (the console or `limes say`) is told it out of band; a command only has to guess
/// it, and `LIMES_HUMAN_DIR` plus the read-only mount (P0-3) takes even that away.
///
/// New sessions keep the inbox at `<session>/human/inbox.jsonl`; sessions that predate that
/// layout keep being drained from the legacy `<session>/inbox.jsonl`, so resuming an old
/// session loses nothing. `LIMES_HUMAN_DIR` (absolute, or relative to the session) replaces
/// the location outright, with no legacy fallback: an operator who moves it means it.
fn session_inbox(session: &Path) -> PathBuf {
    if let Some(dir) = std::env::var_os("LIMES_HUMAN_DIR") {
        let dir = PathBuf::from(dir);
        let dir = if dir.is_absolute() {
            dir
        } else {
            session.join(dir)
        };
        return dir.join("inbox.jsonl");
    }
    let isolated = session.join(HUMAN_DIR).join("inbox.jsonl");
    let legacy = session.join("inbox.jsonl");
    if isolated.exists() || !legacy.exists() {
        isolated
    } else {
        legacy
    }
}

/// The file a running host writes its pid to, so `limes stop` can reach it.
///
/// The human's brake is a **signal**, not a file under the session: `limes stop <id>` reads
/// this pid and sends SIGUSR1. A model's command writing `<session>/stop` (or any other file)
/// changes nothing — that is the point. Before this, a command could forge the person's brake
/// and make the run report `[stopped by the human]`. The pid is published before the guest
/// starts and removed when the run ends.
///
/// Residual risk: this removes the *file* a command could write, not the effect of PID-namespace
/// sharing. Commands are normally wrapped in their own user+PID namespace (`shell_prefix`), so
/// they cannot see or signal this process. Where a host forbids that wrapper, a command can read
/// this file and send SIGUSR1 itself — but it could already send SIGKILL, so the interface was
/// never the enforcement there: the deployment's namespace (or the container) is. The stop file
/// is gone because it was forgeable *even with* correct isolation, which the signal is not.
pub(crate) const HOST_PID_FILE: &str = "host.pid";

/// Publishes this process as the session's host, and removes the file on the way out.
struct HostPidGuard {
    path: PathBuf,
}

impl HostPidGuard {
    fn publish(session: &Path) -> Result<Self> {
        fs::create_dir_all(session)?;
        let path = session.join(HOST_PID_FILE);
        fs::write(&path, format!("{}\n", std::process::id()))?;
        Ok(Self { path })
    }
}

impl Drop for HostPidGuard {
    fn drop(&mut self) {
        // Best effort: a removed or read-only session directory is not worth failing a
        // finished run over.
        let _ = fs::remove_file(&self.path);
    }
}

/// Read exactly one new whole line from the inbox since `offset`.
///
/// The offset advances only past the bytes of the line that is returned. The previous version
/// advanced past **every** complete line while `control.recv` returned only the first, so a
/// burst of three messages delivered one and silently skipped two. A last line without its
/// newline is left in place for the next call: the writer may still be appending to it.
fn drain_inbox_line(path: &Path, offset: &mut u64) -> Option<String> {
    use std::io::{BufRead, BufReader, Seek, SeekFrom};
    let mut file = fs::File::open(path).ok()?;
    let len = file.metadata().map(|m| m.len()).unwrap_or(0);
    let mut start = *offset;
    if len < start {
        // The file was replaced or truncated: read it from the beginning again rather than
        // stall forever on an offset the new file does not have.
        start = 0;
    }
    if start >= len {
        *offset = start;
        return None;
    }
    if file.seek(SeekFrom::Start(start)).is_err() {
        return None;
    }
    let mut reader = BufReader::new(file);
    loop {
        let mut raw = Vec::new();
        let read = match reader.read_until(b'\n', &mut raw) {
            Ok(read) => read,
            Err(_) => return None,
        };
        if read == 0 {
            break;
        }
        if raw.last() != Some(&b'\n') {
            // A line the writer has not finished: consume nothing, retry on the next call.
            break;
        }
        *offset = start + read as u64;
        start = *offset;
        let line = String::from_utf8_lossy(&raw);
        let line = line.trim();
        if line.is_empty() {
            // A blank line carries no message; skipping it loses nothing.
            continue;
        }
        return Some(line.to_string());
    }
    *offset = start;
    None
}

/// The session subdirectory that holds the model's memory (M2/B6).
///
/// It is a **directory**, not the transcript file, because a deployment mounts it into the
/// sandbox: [`memory::Host::write`] replaces the transcript with tmp+rename, so a single-file
/// bind mount would keep pointing at the replaced inode (ADR 0009 §5). The exact mounts are
/// `<session_memory>:/state/sessions/<id>/memory` on Compose (a named volume `session_memory`
/// mounted at that path in both the agent and the sandbox service) and a `memory` volume on
/// both Pods on K3s (RWO `local-path` + `podAffinity`, or RWX when the cluster has it; with
/// neither, the deployment degrades to `memory.read`/`memory.write` only). The sandbox must
/// never see the session root — only this directory.
const MEMORY_DIR: &str = "memory";

/// The canonical transcript: `<session>/memory/transcript.json`.
///
/// `memory.read`/`memory.write`, the guest and every command's `$LIMES_TRANSCRIPT` use this
/// path. `$LIMES_SESSION_DIR` still names the session directory itself.
fn messages_path(session: &Path) -> PathBuf {
    session.join(MEMORY_DIR).join("transcript.json")
}

/// `<session>/transcript.json`: the pre-M2 transcript path.
///
/// It is kept as a relative symlink to [`messages_path`] so `limes-session`, the console and
/// any older tool that still opens the old name keep working (see [`prepare_transcript`]).
fn legacy_messages_path(session: &Path) -> PathBuf {
    session.join("transcript.json")
}

/// Adopt a pre-M2 `<session>/transcript.json` into `memory/` and leave the old name as a
/// symlink. Idempotent; called at the start of every run (root and sub-agent).
///
/// The rules, in order:
///
/// - A legacy *symlink* is already the link this function would write; leave it alone.
/// - A legacy regular file is **moved** into `memory/` when there is no canonical file yet.
///   A move, not a copy: the canonical file must never be a stale duplicate of the old one,
///   and the old name is about to become a symlink anyway.
/// - When both files exist, `memory/transcript.json` wins: it is what `$LIMES_TRANSCRIPT` and
///   `memory.write` name, i.e. where the model's latest edit went. A `limes ship`/`adopt`
///   bundle carries both names as regular files (a symlink is archived as its target), so an
///   identical legacy copy is dropped; a differing one is preserved as
///   `transcript.json.pre-memory` rather than deleted over.
/// - Finally the legacy name is a **relative** symlink to `memory/transcript.json`, so a
///   session directory moved as a whole (ship/adopt, a volume mount) still resolves.
///
/// Failing to create the link is reported and tolerated: the canonical path is where
/// everything reads and writes, so a filesystem without symlinks loses compatibility with
/// older readers, not the run.
fn prepare_transcript(session: &Path) -> std::io::Result<()> {
    let memory = session.join(MEMORY_DIR);
    fs::create_dir_all(&memory)?;
    let canonical = messages_path(session);
    let legacy = legacy_messages_path(session);

    match fs::symlink_metadata(&legacy) {
        Ok(meta) if meta.file_type().is_symlink() => return Ok(()),
        Ok(meta) if meta.is_file() => {
            if !canonical.exists() {
                fs::rename(&legacy, &canonical)?;
                progress(&format!(
                    "adopted an older transcript into {}",
                    canonical.display()
                ));
            } else {
                let identical = match (fs::read(&legacy), fs::read(&canonical)) {
                    (Ok(a), Ok(b)) => a == b,
                    _ => false,
                };
                if identical {
                    // A bundle unpacked both names with the same bytes; the legacy one is a
                    // redundant regular file, not a second version.
                    fs::remove_file(&legacy)?;
                } else {
                    let backup = session.join("transcript.json.pre-memory");
                    fs::rename(&legacy, &backup)?;
                    progress(&format!(
                        "kept {}; the earlier legacy copy is {}",
                        canonical.display(),
                        backup.display()
                    ));
                }
            }
        }
        _ => {}
    }
    if let Err(error) = link_legacy_transcript(session) {
        progress(&format!(
            "could not link {} to {}: {error}",
            legacy.display(),
            canonical.display()
        ));
    }
    Ok(())
}

/// Point `<session>/transcript.json` at `memory/transcript.json` with a relative symlink.
#[cfg(unix)]
fn link_legacy_transcript(session: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::symlink;
    let legacy = legacy_messages_path(session);
    if fs::symlink_metadata(&legacy).is_ok() {
        // Already the link, or a file that could not be adopted above: leave it as it is
        // rather than deleting something a person may be reading.
        return Ok(());
    }
    symlink(Path::new(MEMORY_DIR).join("transcript.json"), &legacy)
}

/// Without symlinks there is no compatibility name to write; the canonical path stands.
#[cfg(not(unix))]
fn link_legacy_transcript(_session: &Path) -> std::io::Result<()> {
    Ok(())
}

/// USD per 1M tokens. In micro-dollars a token costs exactly the per-million price, so the
/// meter stays integer-only.
/// True when the environment still carries the old switch. It no longer enables anything:
/// enabling a second model loop must be an explicit per-run argument, so that inheriting an
/// environment can never turn it on by accident.
pub fn stale_subagents_env() -> bool {
    std::env::var_os("LIMES_SUBAGENTS").is_some()
}

fn price(name: &str, default: f64) -> f64 {
    std::env::var(name)
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(default)
}

/// Write the session's meta.json from the state, so `limes sessions` sees real progress.
fn persist_meta(state: &HostState, status: &str, summary: Option<&str>) {
    let carried = &state.carried;
    let terminal = status != "running";
    let meta = crate::sessions::Meta {
        session: state.session_id.clone(),
        task: state.task.clone(),
        turns: carried.turns + state.turns,
        in_tokens: carried.in_tokens + state.usage.input_tokens,
        out_tokens: carried.out_tokens + state.usage.output_tokens,
        cached_tokens: carried.cached_tokens + state.usage.cached_tokens,
        cost_usd: carried.cost_usd + state.usage.cost_micros as f64 / 1_000_000.0,
        status: status.to_string(),
        summary: summary.map(|s| s.to_string()),
        started: carried.started.clone(),
        finished: if terminal {
            Some(crate::sessions::now_iso())
        } else {
            None
        },
        harness: carried.harness.clone(),
        component_sha256: carried.component_sha256.clone(),
    };
    // A sub-agent's record can be settled by a cancel on another thread while this write is
    // in flight; `write_agent_meta` serialises the two on the settlement lock and lets the
    // terminal state win, so a progress write cannot put "running" back after a cancel.
    crate::tasks::write_agent_meta(&state.session, &meta);
}

/// Charge a usage report. A gateway that reports the cost directly is trusted over our
/// own price table; otherwise tokens are priced from LIMES_PRICE_*.
/// Progress goes to stderr so a person watching a long run sees it, and so `podman logs`
/// shows it too. `LIMES_QUIET=1` turns it off; stdout stays reserved for the summary.
fn progress_enabled() -> bool {
    std::env::var_os("LIMES_QUIET").is_none_or(|v| v.is_empty())
}

fn progress(line: &str) {
    if progress_enabled() {
        eprintln!("limes: {line}");
    }
}

/// `1234` -> `1.2k`, `524288` -> `524.3k`: the same shape the guest's footer uses.
fn fmt_tokens(n: u64) -> String {
    if n >= 1_000_000 {
        format!("{:.1}M", n as f64 / 1_000_000.0)
    } else if n >= 1_000 {
        format!("{:.1}k", n as f64 / 1_000.0)
    } else {
        n.to_string()
    }
}

/// One line for a command the model asked to run.
///
/// Whitespace is folded rather than cut at the first newline: a heredoc's first line is
/// "cat <<'EOF'", which tells a watcher nothing, while the folded form shows what is being
/// built. The line is bounded so a huge `python -c` cannot flood a terminal.
fn command_preview(shell: &str) -> String {
    let folded = shell.split_whitespace().collect::<Vec<_>>().join(" ");
    let mut shown: String = folded.chars().take(120).collect();
    if folded.chars().count() > 120 {
        shown.push('…');
    }
    shown
}

fn charge_reported(usage: &mut UsageSnapshot, reported: &crate::llm::Usage) {
    usage.input_tokens = usage.input_tokens.saturating_add(reported.input);
    usage.output_tokens = usage.output_tokens.saturating_add(reported.output);
    usage.cached_tokens = usage.cached_tokens.saturating_add(reported.cached);
    if let Some(micros) = reported.cost_micros {
        usage.cost_micros = usage.cost_micros.saturating_add(micros);
    } else {
        let in_price = price("LIMES_PRICE_IN", 0.15);
        let out_price = price("LIMES_PRICE_OUT", 0.60);
        let cached_price = price("LIMES_PRICE_CACHED", in_price);
        let billable_in = reported.input.saturating_sub(reported.cached);
        let micros = billable_in as f64 * in_price
            + reported.cached as f64 * cached_price
            + reported.output as f64 * out_price;
        usage.cost_micros = usage.cost_micros.saturating_add(micros.round() as u64);
    }
}

fn charge(usage: &mut UsageSnapshot, input: u64, output: u64, cached: u64) {
    let price_in = price("LIMES_PRICE_IN", 0.0);
    let price_out = price("LIMES_PRICE_OUT", 0.0);
    let price_cached = price("LIMES_PRICE_CACHED", price_in);
    let micros = (input.saturating_sub(cached)) as f64 * price_in
        + cached as f64 * price_cached
        + output as f64 * price_out;
    usage.input_tokens = usage.input_tokens.saturating_add(input);
    usage.output_tokens = usage.output_tokens.saturating_add(output);
    usage.cached_tokens = usage.cached_tokens.saturating_add(cached);
    usage.cost_micros = usage.cost_micros.saturating_add(micros.round() as u64);
}

/// Process groups that currently have a host-side command in flight.
///
/// Jobs have a table of their own, but a *foreground* command's group would otherwise be
/// invisible: dropping the future kills only the child we spawned, so a `make` tree would
/// survive a Ctrl-C. Registering the group makes "stop everything" mean everything.
/// Process groups that currently have a host-side command in flight.
///
/// Two levels, because both questions get asked:
///
/// - "is this process a stray?" is asked about the **whole session tree**, so a sub-agent's
///   command must look owned to its siblings' reaper;
/// - "stop what I own" is asked about **one session**, so a sub-agent finishing must not kill
///   its sibling's command. (It did, before this split: the shared registry made a finished
///   child reap a running sibling, which showed up as a command dying with exit 124.)
#[derive(Clone, Default, Debug)]
pub struct Inflight {
    /// Groups this session started.
    own: std::sync::Arc<std::sync::Mutex<Vec<i32>>>,
    /// Groups started anywhere in the tree. Also `own` for the session that owns the tree.
    shared: std::sync::Arc<std::sync::Mutex<Vec<i32>>>,
}

pub struct InflightGuard {
    own: std::sync::Arc<std::sync::Mutex<Vec<i32>>>,
    shared: std::sync::Arc<std::sync::Mutex<Vec<i32>>>,
    pgid: i32,
}

fn push_unique(list: &std::sync::Arc<std::sync::Mutex<Vec<i32>>>, pgid: i32) {
    if let Ok(mut groups) = list.lock() {
        if !groups.contains(&pgid) {
            groups.push(pgid);
        }
    }
}

fn drop_group(list: &std::sync::Arc<std::sync::Mutex<Vec<i32>>>, pgid: i32) {
    if let Ok(mut groups) = list.lock() {
        groups.retain(|g| *g != pgid);
    }
}

fn snapshot(list: &std::sync::Arc<std::sync::Mutex<Vec<i32>>>) -> Vec<i32> {
    list.lock().map(|g| g.clone()).unwrap_or_default()
}

impl Inflight {
    /// The registry for a session that owns its tree. `own` stays separate from `shared` even
    /// here, or "stop what I own" would stop the whole tree — which killed a sibling's command
    /// mid-run the first time this was written.
    pub fn new() -> Self {
        Self {
            own: std::sync::Arc::new(std::sync::Mutex::new(Vec::new())),
            shared: std::sync::Arc::new(std::sync::Mutex::new(Vec::new())),
        }
    }

    /// A registry for a sub-agent: its own groups plus the tree's.
    pub fn child_of(&self) -> Self {
        Self {
            own: std::sync::Arc::new(std::sync::Mutex::new(Vec::new())),
            shared: self.shared.clone(),
        }
    }

    pub fn add(&self, pgid: i32) -> InflightGuard {
        push_unique(&self.own, pgid);
        push_unique(&self.shared, pgid);
        InflightGuard {
            own: self.own.clone(),
            shared: self.shared.clone(),
            pgid,
        }
    }

    /// Groups this session is running.
    pub fn known(&self) -> Vec<i32> {
        snapshot(&self.own)
    }

    /// Groups anywhere in the tree, for stray detection.
    pub fn known_tree(&self) -> Vec<i32> {
        let mut all = snapshot(&self.shared);
        for pgid in snapshot(&self.own) {
            if !all.contains(&pgid) {
                all.push(pgid);
            }
        }
        all
    }

    /// Stop what **this** session started.
    pub fn kill_own(&self) {
        for pgid in snapshot(&self.own) {
            signal_group(pgid, libc::SIGTERM);
            signal_group(pgid, libc::SIGKILL);
        }
    }

    /// Stop everything in the tree: only the session that owns it should do this.
    pub fn kill_all(&self) {
        for pgid in self.known_tree() {
            signal_group(pgid, libc::SIGTERM);
            signal_group(pgid, libc::SIGKILL);
        }
    }
}

impl Drop for InflightGuard {
    fn drop(&mut self) {
        // A sibling may still own the same group id, so only drop what we recorded here.
        drop_group(&self.own, self.pgid);
        drop_group(&self.shared, self.pgid);
    }
}

async fn pump_output(
    mut reader: impl tokio::io::AsyncRead + Unpin + Send + 'static,
    tx: tokio::sync::mpsc::Sender<Vec<u8>>,
) {
    use tokio::io::AsyncReadExt;
    let mut buf = [0u8; 8192];
    loop {
        match reader.read(&mut buf).await {
            Ok(0) => break,
            Ok(n) => {
                if tx.send(buf[..n].to_vec()).await.is_err() {
                    break;
                }
            }
            Err(_) => break,
        }
    }
}

// ---------------------------------------------------------------------------
// The live command log `limes watch` tails
// ---------------------------------------------------------------------------

/// Where the host publishes a running command's raw output for `limes watch`.
fn live_log_path(session: &Path) -> PathBuf {
    session.join("log").join("live-command.txt")
}

/// Create/truncate the live log for one command with its `$ <shell>` header.
///
/// Best effort: a live log is display state, never evidence, so a write failure is ignored
/// and never fails the command.
fn live_log_start(path: &Path, shell: &str) {
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    if let Ok(mut file) = fs::File::create(path) {
        use std::io::Write;
        let _ = writeln!(file, "$ {shell}");
        let _ = file.flush();
    }
}

/// Append raw output bytes and flush, so a tail sees each chunk as it arrives. Best effort.
fn live_log_append_bytes(path: &Path, bytes: &[u8]) {
    if bytes.is_empty() {
        return;
    }
    if let Ok(mut file) = fs::OpenOptions::new().append(true).open(path) {
        use std::io::Write;
        let _ = file.write_all(bytes);
        let _ = file.flush();
    }
}

/// Append text to the live log. Best effort.
fn live_log_append(path: &Path, text: &str) {
    live_log_append_bytes(path, text.as_bytes());
}

fn live_log_remove(path: &Path) {
    let _ = fs::remove_file(path);
}

/// Keeps `<session>/log/live-command.txt` for exactly as long as the command runs.
///
/// Creation truncates any previous command's file; dropping removes it on every exit path
/// (completion, stop, hang, reader drop, or an error after the command started).
struct LiveLogGuard {
    path: PathBuf,
}

impl LiveLogGuard {
    fn start(path: PathBuf, shell: &str) -> Self {
        live_log_start(&path, shell);
        Self { path }
    }
}

impl Drop for LiveLogGuard {
    fn drop(&mut self) {
        live_log_remove(&self.path);
    }
}

/// Default cap on the text one command hands back to the model, in bytes.
const DEFAULT_MAX_OUTPUT_BYTES: usize = 1024 * 1024;

/// The output cap in force for this run: `LIMES_MAX_OUTPUT`, else 1 MiB.
///
/// This is a bound on what the host holds and what enters the transcript, not on what the
/// command may print: the command still runs, its output is just no longer all remembered.
fn max_output_bytes() -> usize {
    static CAP: std::sync::OnceLock<usize> = std::sync::OnceLock::new();
    *CAP.get_or_init(|| {
        std::env::var("LIMES_MAX_OUTPUT")
            .ok()
            .and_then(|v| v.trim().parse::<usize>().ok())
            .filter(|v| *v > 0)
            .unwrap_or(DEFAULT_MAX_OUTPUT_BYTES)
    })
}

/// What a truncated output ends with, so the model is never handed a silent cut.
fn truncation_marker(cap: usize) -> String {
    format!("\n[output truncated at {cap} bytes]")
}

/// What one command produced, and what the host had to do to it.
#[derive(Debug)]
struct ShellOutcome {
    code: u32,
    output: String,
    /// The output hit the cap; `output` carries the truncation marker.
    truncated: bool,
    /// The host ended the command itself: the human's brake, or a `stop_on` match. A deadline
    /// is not this — the model chose the deadline, and the command ran to it.
    stopped_early: bool,
}

/// Keep the tail of a long output; the model wants the failure, not a gigabyte.
///
/// Returns whether anything was dropped, so the caller can say so in the result and the exec
/// record instead of reporting a clean run with a silently shortened output.
fn trim_tail(text: &mut String, cap: usize) -> bool {
    if text.len() <= cap {
        return false;
    }
    let mut cut = text.len() - cap;
    while cut < text.len() && !text.is_char_boundary(cut) {
        cut += 1;
    }
    text.drain(..cut);
    true
}

/// Apply the output cap to a finished command's text, keeping its beginning and its end.
///
/// The first lines say what the command was doing; the last lines say why it failed. Both are
/// useful, and neither is worth a gigabyte in memory or in the transcript. Returns the text
/// and whether it was truncated.
fn cap_output(output: String, cap: usize) -> (String, bool) {
    if output.len() <= cap {
        return (output, false);
    }
    let half = cap / 2;
    let mut head_end = half;
    while head_end > 0 && !output.is_char_boundary(head_end) {
        head_end -= 1;
    }
    let mut tail_start = output.len() - half;
    while tail_start < output.len() && !output.is_char_boundary(tail_start) {
        tail_start += 1;
    }
    let mut capped = String::with_capacity(cap + 64);
    capped.push_str(&output[..head_end]);
    capped.push_str(&truncation_marker(cap));
    capped.push_str(&output[tail_start..]);
    (capped, true)
}

/// Apply the cap to a command whose pipes were already capped while reading.
///
/// The pipe may have dropped bytes while the combined text still fits under the cap (one
/// pipe capped, the other empty), in which case the marker has not been added yet; the drop
/// must never be silent, so it is added here.
fn cap_pipe_output(text: String, cap: usize, pipe_capped: bool) -> (String, bool) {
    let (mut text, capped_by_text) = cap_output(text, cap);
    let truncated = pipe_capped || capped_by_text;
    if pipe_capped && !capped_by_text {
        text.push_str(&truncation_marker(cap));
    }
    (text, truncated)
}

/// Whether an `LIMES_ALLOW_*` grant is on. The launcher writes `0` for a withheld
/// capability (`LIMES_ALLOW_SHELL`, `LIMES_ALLOW_FORGE`); a bare CLI/legacy run without
/// the variable keeps the historical grant. `0/false/no/off` deny, case-insensitively.
fn grant_allowed_value(value: Option<&str>) -> bool {
    match value {
        Some(value) => !matches!(
            value.trim().to_ascii_lowercase().as_str(),
            "0" | "false" | "no" | "off"
        ),
        None => true,
    }
}

/// Whether this session granted arbitrary shell execution. The launcher writes
/// `LIMES_ALLOW_SHELL=0` for a tool-first session; a bare CLI/legacy run without the
/// variable keeps the historical shell profile.
fn shell_allowed_value(value: Option<&str>) -> bool {
    grant_allowed_value(value)
}

pub(crate) fn shell_allowed() -> bool {
    shell_allowed_value(std::env::var("LIMES_ALLOW_SHELL").ok().as_deref())
}

/// Whether this session granted building tool artifacts. The console/launcher always
/// writes `LIMES_ALLOW_FORGE` (`allow_forge`, off by default); unset keeps the bare
/// CLI/legacy profile. This is a best-effort grant check, not a security boundary: the
/// builder image is the real gate (ADR 0029).
fn forge_allowed_value(value: Option<&str>) -> bool {
    grant_allowed_value(value)
}

pub(crate) fn forge_allowed() -> bool {
    forge_allowed_value(std::env::var("LIMES_ALLOW_FORGE").ok().as_deref())
}

/// The tool-first bridge: when arbitrary shell is denied, the only command that may
/// run is the MCP client itself. This keeps a tool-first session useful without handing
/// it a general shell, and the MCP bridge is the chosen call path (no typed `tools`
/// import, ADR 0029). It is deliberately a narrow, quote-aware prefix check, not a
/// general shell parser.
pub(crate) fn tool_bridge_command(shell: &str) -> bool {
    let command = shell.trim();
    if !(command == "limes-mcp" || command.starts_with("limes-mcp ")) {
        return false;
    }
    let mut single = false;
    let mut double = false;
    for c in command.chars() {
        match c {
            '\'' if !double => single = !single,
            '"' if !single => double = !double,
            '\n' | '\r' | ';' | '|' | '&' | '<' | '>' | '`' | '$' => return false,
            _ => {}
        }
    }
    !single && !double
}

/// Best-effort forge check: only the first whitespace-separated token is inspected, and
/// it is matched by basename (`limes-forge`, `/usr/local/bin/limes-forge`, `./limes-forge`).
/// The whole command is not scanned: this is an operator-policy nudge for direct forge
/// invocations, not a shell parser or a security boundary — the builder image is the gate.
fn direct_forge_command(shell: &str) -> bool {
    let Some(first) = shell.split_whitespace().next() else {
        return false;
    };
    Path::new(first).file_name().and_then(|name| name.to_str()) == Some("limes-forge")
}

/// Why a command was refused, so each command path can return the specific refusal
/// (`shell_denied` or `forge_denied`) that reaches the model.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CommandDenial {
    Shell,
    Forge,
}

impl CommandDenial {
    fn error(self) -> anyhow::Error {
        match self {
            Self::Shell => shell_denied(),
            Self::Forge => forge_denied(),
        }
    }
}

/// The permission matrix, kept pure so the grants can be tested without touching the
/// process environment. Shell decides first (tool-first still runs only `limes-mcp`);
/// with shell on, a direct `limes-forge` command additionally needs the forge grant.
fn command_denial_from(shell: &str, shell_grant: bool, forge_grant: bool) -> Option<CommandDenial> {
    if !(shell_grant || tool_bridge_command(shell)) {
        return Some(CommandDenial::Shell);
    }
    if direct_forge_command(shell) && !forge_grant {
        return Some(CommandDenial::Forge);
    }
    None
}

fn command_denial(shell: &str) -> Option<CommandDenial> {
    command_denial_from(shell, shell_allowed(), forge_allowed())
}

fn permission_denied(shell: &str) -> Option<anyhow::Error> {
    command_denial(shell).map(CommandDenial::error)
}

/// Whether a command may run under this session's grants. Shared by the local runner and
/// the remote sandbox's pre-flight; local callers use [`permission_denied`] so they can
/// return the specific forge or shell refusal.
pub(crate) fn shell_permitted(shell: &str) -> bool {
    command_denial(shell).is_none()
}

fn task_status(state: &abi::TaskState) -> Option<(&'static str, String)> {
    match state {
        abi::TaskState::Running => None,
        abi::TaskState::Cancelled => Some(("cancelled", String::new())),
        abi::TaskState::Failed(message) => Some(("failed", message.clone())),
        abi::TaskState::Done(result) => Some(("succeeded", result.output.clone())),
    }
}

fn journal_task_terminal(
    journal: &crate::journal::Journal,
    seen: &std::sync::Mutex<BTreeSet<u32>>,
    id: u32,
    state: &abi::TaskState,
    timed_out: bool,
) {
    let Some((status, detail)) = task_status(state) else {
        return;
    };
    let already = {
        let mut seen = seen.lock().unwrap_or_else(|e| e.into_inner());
        !seen.insert(id)
    };
    if already {
        return;
    }
    let mut event = serde_json::json!({
        "task_id": id,
        "status": status,
        "detail": detail.chars().take(2048).collect::<String>(),
    });
    if timed_out {
        // A task's own deadline stays `Cancelled` on the wire (WIT has no timeout state);
        // this host fact distinguishes it from a cancel/person stop.
        event["timed_out"] = serde_json::json!(true);
    }
    journal.append("task.finished", event);
}

fn shell_denied() -> anyhow::Error {
    anyhow!(
        "shell is disabled for this session; only limes-mcp tool calls are allowed. The operator must grant shell explicitly at launch for arbitrary commands"
    )
}

/// The refusal a model sees when it tries to invoke `limes-forge` without `allow_forge`.
/// The grant is best-effort (the builder image is the real gate), but the refusal names the
/// missing capability and who must grant it so the model can stop and say so.
fn forge_denied() -> anyhow::Error {
    anyhow!(
        "building a tool artifact needs the forge capability, which is off for this session (LIMES_ALLOW_FORGE=0). The operator must grant allow_forge at launch to run limes-forge"
    )
}

/// A command that has started, registered with the in-flight registry and ready to watch.
struct SpawnedCommand {
    child: tokio::process::Child,
    pgid: Option<i32>,
    _registered: Option<InflightGuard>,
    /// The human-stop counter value when the command started (see [`HUMAN_STOP`]).
    stop_base: u64,
}

/// Start `bash -lc` for a watched or streaming command: piped, in its own process group,
/// registered before the spawn so a stop that arrives while it starts is still aimed at it.
fn spawn_watched_command(
    workdir: &Path,
    shell: &str,
    inflight: &Inflight,
    session: &Path,
) -> Result<SpawnedCommand> {
    if let Some(error) = permission_denied(shell) {
        return Err(error);
    }
    let mut command = shell_command(workdir, session, shell)?;
    command
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);
    command_env(&mut command, session, workdir);
    #[cfg(unix)]
    command.process_group(0);
    // Recorded before the spawn so a stop that arrives while the process starts is still
    // aimed at this command, not at the next one.
    let stop_base = human_stop_base();
    // Hold the spawn/sweep lock until the group is registered, so a concurrent sweep cannot
    // mistake the new child for a stray (see `reaper::SPAWN_LOCK`).
    let _spawn_guard = crate::reaper::SPAWN_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let child = command
        .spawn()
        .map_err(|e| anyhow!("spawning the command: {e}"))?;
    let pgid = child.id().map(|id| id as i32);
    let registered = pgid.map(|pgid| inflight.add(pgid));
    drop(_spawn_guard);
    Ok(SpawnedCommand {
        child,
        pgid,
        _registered: registered,
        stop_base,
    })
}

/// Stop a watched command's whole process group and wait for it, bounded.
async fn kill_watched_group(child: &mut tokio::process::Child, pgid: Option<i32>) {
    if let Some(pgid) = pgid {
        signal_group(pgid, libc::SIGTERM);
        signal_group(pgid, libc::SIGKILL);
    }
    let _ = tokio::time::timeout(std::time::Duration::from_secs(5), child.wait()).await;
}

/// Why a watched command ended, before it is turned into the guest-visible marker.
#[derive(Debug, Clone, PartialEq, Eq)]
enum WatchEnd {
    /// The process exited on its own.
    Completed,
    /// The model's deadline fired; not `stopped_early`.
    Timeout(u32),
    /// No output arrived for `hang_s` seconds; `stopped_early`, exit 124.
    Hang(u32),
    /// Output matched this pattern (the first in list order present); `stopped_early`, exit 124.
    Pattern(String),
    /// The person's SIGUSR1 stopped it; `stopped_early`, exit 130.
    Human,
    /// A streaming reader stopped reading; the host killed the group; `stopped_early`, exit 124.
    ReaderDropped,
}

/// Watch one spawned command's output and turn how it ended into a [`ShellOutcome`].
///
/// Shared by `execute_until` (`run_shell_watch`) and `execute_stream` (`run_shell_stream`):
/// both enforce the same process-group kill, human-stop, deadline, hang window, output cap and
/// stop markers. `on_chunk` returns `false` when the streaming reader is gone; `live` is the
/// live log to append raw output to (best effort); `cancel` is a streaming reader's cancel
/// signal. The watcher task never outlives this function.
#[allow(clippy::too_many_arguments, unused_assignments)]
async fn watch_spawned_command(
    spawned: SpawnedCommand,
    timeout_s: u32,
    stop_on: &[String],
    hang_s: Option<u32>,
    live: Option<&Path>,
    mut on_chunk: impl FnMut(&str) -> bool,
    mut cancel: Option<tokio::sync::watch::Receiver<bool>>,
) -> ShellOutcome {
    let SpawnedCommand {
        mut child,
        pgid,
        _registered,
        stop_base,
    } = spawned;
    let mut stop_flag = None;
    let mut stop_task = None;
    if let Some(pgid) = pgid {
        let (flag, task) = watch_for_stop(pgid, stop_base);
        stop_flag = Some(flag);
        stop_task = Some(task);
    }
    let stopped = stop_flag;

    let (tx, mut rx) = tokio::sync::mpsc::channel::<Vec<u8>>(64);
    if let Some(stdout) = child.stdout.take() {
        let tx = tx.clone();
        tokio::spawn(pump_output(stdout, tx));
    }
    if let Some(stderr) = child.stderr.take() {
        let tx = tx.clone();
        tokio::spawn(pump_output(stderr, tx));
    }
    drop(tx);

    let timeout_s = clamp_command_timeout(timeout_s);
    let deadline =
        tokio::time::Instant::now() + std::time::Duration::from_secs(timeout_s.max(1) as u64);
    let hang_s = hang_s.filter(|seconds| *seconds > 0);
    let mut hang_deadline = hang_s.map(|seconds| {
        tokio::time::Instant::now() + std::time::Duration::from_secs(u64::from(seconds))
    });
    let cap = max_output_bytes();
    let mut text = String::new();
    let mut truncated = false;
    let mut end = WatchEnd::Completed;
    let mut status: Option<std::process::ExitStatus> = None;
    let mut rx_open = true;

    loop {
        let cancel_event = async {
            match cancel.as_mut() {
                Some(receiver) => {
                    let changed = receiver.changed().await;
                    changed.is_err() || *receiver.borrow()
                }
                None => std::future::pending::<bool>().await,
            }
        };
        let hang_event = async {
            match hang_deadline {
                Some(at) => tokio::time::sleep_until(at).await,
                None => std::future::pending::<()>().await,
            }
        };
        tokio::select! {
            result = child.wait() => {
                status = result.ok();
                end = WatchEnd::Completed;
                break;
            }
            bytes = rx.recv(), if rx_open => {
                match bytes {
                    Some(bytes) => {
                        let chunk = String::from_utf8_lossy(&bytes).into_owned();
                        text.push_str(&chunk);
                        truncated |= trim_tail(&mut text, cap);
                        if let Some(path) = live {
                            live_log_append(path, &chunk);
                        }
                        if !on_chunk(&chunk) {
                            end = WatchEnd::ReaderDropped;
                            kill_watched_group(&mut child, pgid).await;
                            break;
                        }
                        if let Some(seconds) = hang_s {
                            hang_deadline = Some(
                                tokio::time::Instant::now()
                                    + std::time::Duration::from_secs(u64::from(seconds)),
                            );
                        }
                        if let Some(pattern) = stop_on
                            .iter()
                            .find(|pattern| !pattern.is_empty() && text.contains(pattern.as_str()))
                        {
                            end = WatchEnd::Pattern(pattern.clone());
                            kill_watched_group(&mut child, pgid).await;
                            break;
                        }
                    }
                    None => {
                        // Both pipes are closed; keep waiting for the child to exit (or for
                        // the deadline/hang/cancel branches) instead of spinning on `None`.
                        rx_open = false;
                    }
                }
            }
            _ = hang_event => {
                end = WatchEnd::Hang(hang_s.unwrap_or(0));
                kill_watched_group(&mut child, pgid).await;
                break;
            }
            _ = cancel_event => {
                end = WatchEnd::ReaderDropped;
                kill_watched_group(&mut child, pgid).await;
                break;
            }
            _ = tokio::time::sleep_until(deadline) => {
                end = WatchEnd::Timeout(timeout_s);
                kill_watched_group(&mut child, pgid).await;
                break;
            }
        }
    }

    // Collect whatever the pipes still hold, briefly. For a streaming command the drained
    // bytes are still events the guest has not seen, so forward them unless the reader is
    // already gone.
    let drain_until = Instant::now() + std::time::Duration::from_millis(200);
    while Instant::now() < drain_until {
        match tokio::time::timeout(std::time::Duration::from_millis(50), rx.recv()).await {
            Ok(Some(bytes)) => {
                let chunk = String::from_utf8_lossy(&bytes).into_owned();
                text.push_str(&chunk);
                truncated |= trim_tail(&mut text, cap);
                if end != WatchEnd::ReaderDropped {
                    let forwarded = on_chunk(&chunk);
                    if let Some(path) = live {
                        live_log_append(path, &chunk);
                    }
                    if !forwarded {
                        end = WatchEnd::ReaderDropped;
                    }
                }
            }
            _ => break,
        }
    }
    if truncated {
        text.push_str(&truncation_marker(cap));
    }

    // The watcher must not outlive the command: a leftover task polls forever and holds a
    // pgid that may later belong to something else, so a stop would kill an unrelated group.
    if let Some(task) = stop_task.take() {
        task.abort();
    }
    if stopped
        .map(|flag| flag.load(std::sync::atomic::Ordering::Relaxed))
        .unwrap_or(false)
    {
        end = WatchEnd::Human;
    }
    let code = status.and_then(|s| s.code()).unwrap_or(124) as u32;
    let mut outcome = ShellOutcome {
        code,
        output: text,
        truncated,
        stopped_early: false,
    };
    match end {
        WatchEnd::Completed => outcome.code = code,
        WatchEnd::Timeout(seconds) => {
            outcome.code = 124;
            append_marker(
                &mut outcome.output,
                &format!("[killed after {seconds}s timeout]"),
            );
        }
        WatchEnd::Hang(seconds) => {
            outcome.code = 124;
            append_marker(
                &mut outcome.output,
                &format!("[stopped early: no output for {seconds}s]"),
            );
            outcome.stopped_early = true;
        }
        WatchEnd::Pattern(pattern) => {
            outcome.code = 124;
            append_marker(
                &mut outcome.output,
                &format!("[stopped early: output matched {pattern:?}]"),
            );
            outcome.stopped_early = true;
        }
        WatchEnd::Human => {
            outcome.code = 130;
            append_marker(&mut outcome.output, "[stopped by the human]");
            outcome.stopped_early = true;
        }
        WatchEnd::ReaderDropped => {
            outcome.code = 124;
            append_marker(
                &mut outcome.output,
                "[stopped early: the reader stopped reading]",
            );
            outcome.stopped_early = true;
        }
    }
    outcome
}

/// `bash -lc` while watching its output, stopping the moment it contains any pattern in
/// `stop_on` (first in list order present) or produces no output for `hang_s` seconds.
///
/// A build that fails in the first two seconds should end in the first two seconds, not at
/// its deadline. The command is still a process group, so stopping it stops its whole tree.
/// The live command log is kept for `limes watch` for as long as the command runs.
async fn run_shell_watch(
    workdir: &Path,
    shell: &str,
    timeout_s: u32,
    stop_on: &[String],
    hang_s: Option<u32>,
    inflight: &Inflight,
    session: &Path,
) -> Result<ShellOutcome> {
    let spawned = spawn_watched_command(workdir, shell, inflight, session)?;
    let live_path = live_log_path(session);
    let _live = LiveLogGuard::start(live_path.clone(), shell);
    Ok(watch_spawned_command(
        spawned,
        timeout_s,
        stop_on,
        hang_s,
        Some(&live_path),
        |_| true,
        None,
    )
    .await)
}

/// `bash -lc` whose output is streamed to a [`CommandStream`] as it arrives.
///
/// The command is spawned before the handle is returned, so a spawn failure is the outer
/// `Err`. The pump task owns the process group and the stop watcher; dropping or cancelling
/// the handle kills the group and finishes the stream with the reader-stopped marker.
async fn run_shell_stream(
    workdir: &Path,
    shell: &str,
    timeout_s: u32,
    hang_s: Option<u32>,
    inflight: &Inflight,
    session: &Path,
) -> Result<crate::sandbox::CommandStream> {
    let spawned = spawn_watched_command(workdir, shell, inflight, session)?;
    let (cancel, cancel_rx) = crate::sandbox::StreamCancel::new();
    let (tx, rx) = tokio::sync::mpsc::unbounded_channel::<crate::sandbox::StreamMsg>();
    tokio::spawn(async move {
        let outcome = watch_spawned_command(
            spawned,
            timeout_s,
            &[],
            hang_s,
            None,
            |chunk| {
                tx.send(crate::sandbox::StreamMsg::Chunk(chunk.to_string()))
                    .is_ok()
            },
            Some(cancel_rx),
        )
        .await;
        let _ = tx.send(crate::sandbox::StreamMsg::Finished(sandbox_exec_result(
            outcome,
        )));
    });
    Ok(crate::sandbox::CommandStream::new(rx, cancel))
}

/// A person's stop requests for this process, counted.
///
/// `limes stop` sends SIGUSR1 to the pid a run publishes in `<session>/host.pid`; the listener
/// below bumps this counter, and every command records the value it saw when it started. A
/// command stops when the value changes, so a request that arrives while nothing is running is
/// not aimed at the next command. Process-wide is right here: one process runs one root
/// session (the invariant), and a sub-agent's command must obey the same brake.
static HUMAN_STOP: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// The value a command records when it starts; see `HUMAN_STOP`.
fn human_stop_base() -> u64 {
    HUMAN_STOP.load(std::sync::atomic::Ordering::Relaxed)
}

/// Install the host-only brake. `false` means this platform cannot carry it.
///
/// This is the **only** stop path — there is no stop file any more. A process that never
/// installs the handler would answer SIGUSR1 with the default action (terminate), so the pid is
/// published only after this succeeded; see `Runtime::run`.
#[cfg(unix)]
fn install_human_stop_listener() -> bool {
    use tokio::signal::unix::{signal, SignalKind};
    match signal(SignalKind::user_defined1()) {
        Ok(mut sig) => {
            tokio::spawn(async move {
                while sig.recv().await.is_some() {
                    HUMAN_STOP.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                }
            });
            true
        }
        Err(_) => false,
    }
}

#[cfg(not(unix))]
fn install_human_stop_listener() -> bool {
    false
}

/// Watch for a person's stop request while a command runs.
///
/// A request is the SIGUSR1 that `limes stop` sends to this process, counted in `HUMAN_STOP`.
/// `base` is the value when the command started, so a request that predates it is not aimed at
/// it — the old code dropped such a leftover stop file at command start for the same reason.
/// The watcher returns its flag **and its task handle**: the caller aborts the handle when the
/// command ends. Without that, every command in a session would leave a task polling forever,
/// holding a pgid that may later belong to something else — a stale signal aimed at a reused
/// pid kills an unrelated process group.
fn watch_for_stop(
    pgid: i32,
    base: u64,
) -> (
    std::sync::Arc<std::sync::atomic::AtomicBool>,
    tokio::task::JoinHandle<()>,
) {
    let stopped = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let flag = stopped.clone();
    let task = tokio::spawn(async move {
        loop {
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
            if HUMAN_STOP.load(std::sync::atomic::Ordering::Relaxed) != base {
                flag.store(true, std::sync::atomic::Ordering::Relaxed);
                signal_group(pgid, libc::SIGTERM);
                tokio::time::sleep(std::time::Duration::from_millis(250)).await;
                signal_group(pgid, libc::SIGKILL);
                return;
            }
        }
    });
    (stopped, task)
}

/// Restore local mode's `[stopped by the human]` shape on a remote result.
///
/// A remote `stopped_early` says "a sandbox killed the group" but not *why*, so the
/// `session_cancel` a person's `limes stop` triggers comes back looking exactly like a
/// deadline. The host is the only party that saw the signal — the process-wide counter above —
/// so it is the one that can relabel the result, and it only does so when a kill actually
/// happened: a stop that arrives after a command finished does not rewrite that command's
/// answer.
fn apply_human_stop(
    mut result: crate::sandbox::ExecResult,
    backend: &str,
    base: u64,
) -> crate::sandbox::ExecResult {
    // `local`'s runner already detected the signal and wrote the marker itself.
    if backend == "local" || human_stop_base() == base {
        return result;
    }
    if !result.stopped_early && result.exit_code != 124 {
        return result;
    }
    // Drop the deadline marker the remote backend added (it cannot tell a person from the
    // guest's own timeout); this phrase is generated by the provider's timeout marker.
    if let Some(index) = result.output.rfind("\n[killed after ") {
        if result.output.ends_with("s timeout]") {
            result.output.truncate(index);
        }
    }
    append_marker(&mut result.output, "[stopped by the human]");
    result.exit_code = 130;
    result.stopped_early = true;
    result
}

/// Run a command in the background: its output goes straight to a log file, and the caller
/// gets the exit code, whether *we* stopped it (deadline, a person's brake, or cancel), and
/// whether the deadline was what stopped it (so the task can mark its log and the model can
/// tell a timeout from a cancel).
#[allow(clippy::too_many_arguments)]
pub async fn run_shell_report(
    workdir: &Path,
    shell: &str,
    timeout_s: u32,
    inflight: &Inflight,
    session: &Path,
    log_abs: &Path,
    killed: &std::sync::Arc<std::sync::atomic::AtomicBool>,
) -> Result<(u32, bool, bool)> {
    if let Some(error) = permission_denied(shell) {
        return Err(error);
    }
    let out = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(log_abs)
        .map_err(|e| anyhow!("opening the task log: {e}"))?;
    let err = out.try_clone().map_err(|e| anyhow!("{e}"))?;

    let mut command = shell_command(workdir, session, shell)?;
    command
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::from(out))
        .stderr(std::process::Stdio::from(err))
        .kill_on_drop(true);
    command_env(&mut command, session, workdir);
    #[cfg(unix)]
    command.process_group(0);

    // Recorded before the spawn so a stop that arrives while the process starts is still
    // aimed at this command, not at the next one.
    let stop_base = human_stop_base();
    let spawn_guard = crate::reaper::SPAWN_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let mut child = command
        .spawn()
        .map_err(|e| anyhow!("spawning the command: {e}"))?;
    let pgid = child.id().map(|id| id as i32);
    let _registered = pgid.map(|pgid| inflight.add(pgid));
    drop(spawn_guard);

    let mut stop_flag = None;
    let mut stop_task = None;
    if let Some(pgid) = pgid {
        let (flag, task) = watch_for_stop(pgid, stop_base);
        stop_flag = Some(flag);
        stop_task = Some(task);
    }

    let mut stopped_by_us = false;
    let mut timed_out = false;
    let status = match tokio::time::timeout(
        std::time::Duration::from_secs(u64::from(timeout_s.max(1))),
        child.wait(),
    )
    .await
    {
        Ok(Ok(status)) => Some(status),
        Ok(Err(e)) => {
            if let Some(task) = stop_task.take() {
                task.abort();
            }
            return Err(anyhow!("the command failed to run: {e}"));
        }
        Err(_) => {
            // The deadline kills the group, not just the shell it spawned.
            if let Some(pgid) = pgid {
                signal_group(pgid, libc::SIGTERM);
                tokio::time::sleep(std::time::Duration::from_millis(250)).await;
                signal_group(pgid, libc::SIGKILL);
            }
            let _ = tokio::time::timeout(std::time::Duration::from_secs(5), child.wait()).await;
            stopped_by_us = true;
            timed_out = true;
            None
        }
    };
    if let Some(task) = stop_task.take() {
        task.abort();
    }
    if stop_flag
        .map(|flag| flag.load(std::sync::atomic::Ordering::Relaxed))
        .unwrap_or(false)
        || killed.load(std::sync::atomic::Ordering::Relaxed)
    {
        stopped_by_us = true;
    }
    let code = status.and_then(|s| s.code()).unwrap_or(124) as u32;
    Ok((code, stopped_by_us, timed_out))
}

/// Send a signal to the command's whole process group.
///
/// A negative pid addresses the group; the command was spawned with `process_group(0)`, so
/// its group id is its own pid. `ESRCH` simply means nothing is left to signal.
#[cfg(unix)]
fn signal_group(pgid: i32, signal: i32) {
    unsafe {
        libc::kill(-pgid, signal);
    }
}

/// Read a pipe to the end, but never block forever: a process that escaped the group can
/// hold the write end open after the deadline, and the timeout message must still return.
async fn drain<T: Default>(mut task: tokio::task::JoinHandle<T>) -> T {
    tokio::select! {
        result = &mut task => result.unwrap_or_default(),
        _ = tokio::time::sleep(std::time::Duration::from_millis(500)) => {
            task.abort();
            T::default()
        }
    }
}

/// Read a pipe, keeping at most `cap` bytes: the end of the output most of all.
///
/// The tail is what says why a command failed, so it is kept; the head is kept too because it
/// says what the command was doing. Everything in between is dropped, so a command printing a
/// gigabyte cannot grow the host's memory (and then the transcript) without bound. Returns the
/// bytes and whether anything was dropped.
/// Append a factual marker to command output without adding a blank line when the command
/// already ended with one (or when it printed nothing): `before` becomes
/// `before\n[marker]`, `before\n` also becomes `before\n[marker]`, and empty output becomes
/// `[marker]`. The marker is the host's fact, never a prefix the command can forge.
fn append_marker(text: &mut String, marker: &str) {
    if !text.is_empty() && !text.ends_with('\n') {
        text.push('\n');
    }
    text.push_str(marker);
}

#[cfg(test)]
async fn read_pipe_capped(
    reader: impl tokio::io::AsyncRead + Unpin,
    cap: usize,
) -> (Vec<u8>, bool) {
    read_pipe_capped_live(reader, cap, None).await
}

/// [`read_pipe_capped`], optionally mirroring each chunk to the live command log for
/// `limes watch`. The live write is best effort and never affects the capped reader's result.
async fn read_pipe_capped_live(
    mut reader: impl tokio::io::AsyncRead + Unpin,
    cap: usize,
    live: Option<PathBuf>,
) -> (Vec<u8>, bool) {
    use tokio::io::AsyncReadExt;
    let half = (cap / 2).max(1);
    let mut head: Vec<u8> = Vec::new();
    let mut tail: Vec<u8> = Vec::with_capacity(half * 2);
    let mut total = 0usize;
    let mut buf = [0u8; 8192];
    loop {
        let read = match reader.read(&mut buf).await {
            Ok(0) => break,
            Ok(read) => read,
            Err(_) => break,
        };
        if let Some(path) = live.as_deref() {
            live_log_append_bytes(path, &buf[..read]);
        }
        total += read;
        if head.len() < half {
            let take = (half - head.len()).min(read);
            head.extend_from_slice(&buf[..take]);
            tail.extend_from_slice(&buf[take..read]);
        } else {
            tail.extend_from_slice(&buf[..read]);
        }
        // Amortised: let the tail grow to 2x and drop one half, instead of moving it on every
        // read.
        if tail.len() > half * 2 {
            let drop = tail.len() - half;
            tail.drain(..drop);
        }
    }
    if tail.len() > half {
        let drop = tail.len() - half;
        tail.drain(..drop);
    }
    let mut bytes = head;
    bytes.extend_from_slice(&tail);
    (bytes, total > cap)
}

/// `bash -lc` in its own process group, with a deadline.
///
/// The deadline kills the *group*, not just the child: a command like `make -j` spawns a
/// tree, and killing only the shell would leave the tree running after the model was told
/// the command was stopped. SIGTERM gets a short grace period so a command can clean up,
/// then SIGKILL finishes the job.
/// Environment every command inherits: where its transcript is, so the model can edit it.
fn session_env(session: &Path) -> (String, String) {
    (
        messages_path(session).to_string_lossy().to_string(),
        session.to_string_lossy().to_string(),
    )
}

/// Variables a command must never inherit.
///
/// Two kinds of danger, both real in a development run where this host holds the key:
///
/// - the human's write surface (`LIMES_INBOX`, `LIMES_HUMAN_DIR`): a command that could name
///   the inbox could append a line the host reads back as a person speaking;
/// - the model's own route and identity (`LIMES_API_KEY`, `LIMES_LLM_PROXY`, `LIMES_API_BASE`,
///   `LIMES_API_STYLE`, `LIMES_MODEL`) plus the runtime's own knobs (`LIMES_HOME`,
///   `LIMES_AGENT_COMPONENT`): together they let a command start a nested `limes` session —
///   a second loop with its own budget counter, outside every cap this process enforces — or
///   call the provider directly past this host's metering.
///
/// They are removed rather than merely left unset, so an operator's environment cannot leak
/// them into a command.
const COMMAND_ENV_REMOVED: &[&str] = &[
    "LIMES_INBOX",
    "LIMES_HUMAN_DIR",
    "LIMES_API_KEY",
    "LIMES_GATEWAY_KEY_FILE",
    "LIMES_PROVIDER_KEY",
    "LIMES_PROVIDER_KEY_FILE",
    "LIMES_LLM_PROXY",
    "LIMES_API_BASE",
    "LIMES_API_STYLE",
    "LIMES_MODEL",
    "LIMES_HOME",
    "LIMES_AGENT_COMPONENT",
];

/// Pin one command's environment to the model's own memory and workdir: its transcript,
/// session directory and the absolute directory it actually runs in (`LIMES_WORKDIR`), and
/// nothing that could name a person, a credential or the runtime. Setting `LIMES_WORKDIR`
/// here keeps it truthful for plain exec, shell tasks with a `workdir`, and the child
/// commands of an agent task (the process environment can hold the parent's value or none).
fn command_env(command: &mut Command, session: &Path, workdir: &Path) {
    let (transcript, session_dir) = session_env(session);
    // `state.workdir` can be the relative "." (a bare CLI run with LIMES_WORKDIR unset);
    // the model-facing contract says $LIMES_WORKDIR names the command's directory, so make
    // it absolute the same way `current_dir` resolves it.
    let workdir = std::path::absolute(workdir).unwrap_or_else(|_| workdir.to_path_buf());
    command
        .env("LIMES_TRANSCRIPT", transcript)
        .env("LIMES_SESSION_DIR", session_dir)
        .env("LIMES_WORKDIR", workdir);
    for name in COMMAND_ENV_REMOVED {
        command.env_remove(name);
    }
}

/// An operator's ceiling on command timeouts, for harness comparisons and for deployments
/// that want a hard cap. Unset means the model's timeout stands; a smaller model-chosen
/// timeout is never raised.
pub(crate) fn clamp_command_timeout(timeout_s: u32) -> u32 {
    static CAP: std::sync::OnceLock<Option<u32>> = std::sync::OnceLock::new();
    match CAP.get_or_init(|| {
        std::env::var("LIMES_MAX_COMMAND_TIMEOUT")
            .ok()
            .and_then(|v| v.parse::<u32>().ok())
            .filter(|v| *v > 0)
    }) {
        Some(cap) => timeout_s.min(*cap),
        None => timeout_s,
    }
}

/// Resolve one task's `workdir` to a directory **inside** the session workdir.
///
/// A relative path joins the session workdir; an absolute path is accepted only when it is
/// already inside it. `..`, root/prefix components and symlinked path components are refused,
/// and missing directories are created one component at a time. That closes the bwrap escape
/// where a model-chosen task `workdir` could otherwise bind the session root (with
/// `meta.json`/`exec.jsonl`) or an arbitrary host directory read-write. `None` or blank keeps
/// the session workdir. Both shell and agent tasks use this helper.
pub(crate) fn resolve_task_workdir(parent: &Path, workdir: Option<&str>) -> Result<PathBuf, String> {
    let Some(raw) = workdir.map(str::trim).filter(|value| !value.is_empty()) else {
        return Ok(parent.to_path_buf());
    };
    let root = std::fs::canonicalize(parent)
        .map_err(|error| format!("resolving the task workdir {}: {error}", parent.display()))?;
    let raw_path = Path::new(raw);
    let relative = if raw_path.is_absolute() {
        match raw_path
            .strip_prefix(parent)
            .or_else(|_| raw_path.strip_prefix(&root))
        {
            Ok(rest) => rest.to_path_buf(),
            Err(_) => {
                return Err(format!(
                    "workdir {raw:?} must stay inside the task working directory"
                ))
            }
        }
    } else {
        raw_path.to_path_buf()
    };
    let mut current = root.clone();
    for component in relative.components() {
        match component {
            std::path::Component::CurDir => {}
            std::path::Component::ParentDir => {
                return Err(format!("workdir {raw:?} must not contain '..'"))
            }
            std::path::Component::Normal(part) => {
                current.push(part);
                match std::fs::symlink_metadata(&current) {
                    Ok(meta) => {
                        if meta.file_type().is_symlink() {
                            return Err(format!(
                                "workdir {raw:?} must not traverse a symlink"
                            ));
                        }
                        if !meta.is_dir() {
                            return Err(format!("workdir {raw:?} is not a directory"));
                        }
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                        std::fs::create_dir(&current).map_err(|error| {
                            format!("creating workdir {}: {error}", current.display())
                        })?;
                    }
                    Err(error) => {
                        return Err(format!(
                            "inspecting workdir component {}: {error}",
                            current.display()
                        ))
                    }
                }
            }
            std::path::Component::RootDir | std::path::Component::Prefix(_) => {
                return Err(format!(
                    "workdir {raw:?} must stay inside the task working directory"
                ))
            }
        }
    }
    let resolved = std::fs::canonicalize(&current)
        .map_err(|error| format!("resolving workdir {}: {error}", current.display()))?;
    if !resolved.starts_with(&root) {
        return Err(format!(
            "workdir {raw:?} must stay inside the task working directory"
        ));
    }
    Ok(resolved)
}

/// `bash -lc` with a deadline.
///
/// `live` mirrors each pipe chunk to `<session>/log/live-command.txt` for `limes watch`
/// (the single foreground command does; concurrent batch commands do not, so they cannot
/// interleave in one tail).
async fn run_shell(
    workdir: &Path,
    shell: &str,
    timeout_s: u32,
    inflight: &Inflight,
    session: &Path,
    live: bool,
) -> Result<ShellOutcome> {
    if let Some(error) = permission_denied(shell) {
        return Err(error);
    }
    let timeout_s = clamp_command_timeout(timeout_s);
    let mut command = shell_command(workdir, session, shell)?;
    command
        // Both watched and background commands already close stdin; the plain/batch path
        // must too, or a command like `cat` could read the host's stdin (or block on it).
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);
    command_env(&mut command, session, workdir);
    #[cfg(unix)]
    command.process_group(0);
    // Recorded before the spawn so a stop that arrives while the process starts is still
    // aimed at this command, not at the next one.
    let stop_base = human_stop_base();
    let spawn_guard = crate::reaper::SPAWN_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let mut child = command
        .spawn()
        .map_err(|e| anyhow!("spawning the command: {e}"))?;
    let pgid = child.id().map(|id| id as i32);
    // Hold the registration until this function returns, so an interrupt can find it.
    let _registered = pgid.map(|pgid| inflight.add(pgid));
    drop(spawn_guard);
    let mut stop_flag = None;
    let mut stop_task = None;
    if let Some(pgid) = pgid {
        let (flag, task) = watch_for_stop(pgid, stop_base);
        stop_flag = Some(flag);
        stop_task = Some(task);
    }
    let stopped = stop_flag;

    let cap = max_output_bytes();
    let live_path = live.then(|| live_log_path(session));
    // Created after a successful spawn so a refused/failed start leaves no live file, and
    // dropped on every exit path so `limes watch` never tails a finished command.
    let _live = live_path
        .as_ref()
        .map(|path| LiveLogGuard::start(path.clone(), shell));
    let stdout = child.stdout.take().expect("stdout is piped");
    let stderr = child.stderr.take().expect("stderr is piped");
    let out_task = tokio::spawn(read_pipe_capped_live(stdout, cap, live_path.clone()));
    let err_task = tokio::spawn(read_pipe_capped_live(stderr, cap, live_path.clone()));

    let deadline = Duration::from_secs(timeout_s.max(1) as u64);
    let mut killed = false;
    let status = match tokio::time::timeout(deadline, child.wait()).await {
        Ok(Ok(status)) => Some(status),
        Ok(Err(e)) => return Err(anyhow!("the command failed to run: {e}")),
        Err(_) => {
            if let Some(pgid) = pgid {
                signal_group(pgid, libc::SIGTERM);
                tokio::time::sleep(Duration::from_millis(250)).await;
                signal_group(pgid, libc::SIGKILL);
            }
            // Reap the child ourselves so it cannot become a zombie we own.
            let _ = tokio::time::timeout(Duration::from_secs(5), child.wait()).await;
            killed = true;
            None
        }
    };

    // Both pipes at once: serially, a stray holding one of them doubles the penalty.
    let ((out_bytes, out_capped), (err_bytes, err_capped)) =
        tokio::join!(drain(out_task), drain(err_task));
    let mut text = String::from_utf8_lossy(&out_bytes).into_owned();
    text.push_str(&String::from_utf8_lossy(&err_bytes));
    let pipe_capped = out_capped || err_capped;
    let human_stopped = stopped
        .map(|flag| flag.load(std::sync::atomic::Ordering::Relaxed))
        .unwrap_or(false);
    if human_stopped {
        let (mut text, truncated) = cap_pipe_output(text, cap, pipe_capped);
        append_marker(&mut text, "[stopped by the human]");
        if let Some(task) = stop_task.take() {
            task.abort();
        }
        return Ok(ShellOutcome {
            code: 130,
            output: text,
            truncated,
            stopped_early: true,
        });
    }
    if let Some(task) = stop_task.take() {
        task.abort();
    }
    match status {
        Some(status) => {
            let (text, truncated) = cap_pipe_output(text, cap, pipe_capped);
            Ok(ShellOutcome {
                code: status.code().unwrap_or(124) as u32,
                output: text,
                truncated,
                stopped_early: false,
            })
        }
        None if killed => {
            // The deadline killed the process tree; whatever it printed before that is still
            // the model's evidence (a failing build's first error), so keep it and append the
            // same marker `execute-until` and the OpenSandbox backend use.
            let (mut text, truncated) = cap_pipe_output(text, cap, pipe_capped);
            append_marker(
                &mut text,
                &format!("[killed after {timeout_s}s timeout]"),
            );
            Ok(ShellOutcome {
                code: 124,
                output: text,
                truncated,
                stopped_early: false,
            })
        }
        None => {
            let (text, truncated) = cap_pipe_output(text, cap, pipe_capped);
            Ok(ShellOutcome {
                code: 124,
                output: text,
                truncated,
                stopped_early: false,
            })
        }
    }
}

// ---------------------------------------------------------------------------
// The `local` backend: the Sandbox trait over the command runner above
// ---------------------------------------------------------------------------

/// Map what the in-process runner produced into the seam's result.
///
/// `ShellOutcome` carries the `truncated` bit that a remote backend cannot always report
/// (mismatch 1 in `sandbox.rs`), and this backend is the place that knows it, so the exec
/// record keeps the real A7 flag instead of a hardcoded `false`.
fn sandbox_exec_result(outcome: ShellOutcome) -> crate::sandbox::ExecResult {
    crate::sandbox::ExecResult {
        exit_code: outcome.code,
        output: outcome.output,
        stopped_early: outcome.stopped_early,
        truncated: outcome.truncated,
    }
}

/// The `work.*` background half of `LocalSandbox`.
///
/// The host routes background work above the trait — the in-process table for agent tasks and
/// for every task in local mode, a remote provider for shell tasks when one is configured —
/// so this backend never serves a handle. The rejection says exactly that, so a caller never mistakes it for a
/// backend fault or a missing feature.
fn local_tasks_not_routed<T: Send + 'static>(
    what: &'static str,
) -> crate::sandbox::BoxFuture<'static, crate::sandbox::SandboxResult<T>> {
    Box::pin(async move {
        Err(crate::sandbox::SandboxError::Unsupported(format!(
            "LocalSandbox::{what} is not used: background tasks are served by the in-process \
             task table, not by the command backend"
        )))
    })
}

impl crate::sandbox::Sandbox for crate::sandbox::LocalSandbox {
    fn execute(
        &self,
        shell: String,
        timeout_s: u32,
    ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<crate::sandbox::ExecResult>>
    {
        let workdir = self.workdir().to_path_buf();
        let session = self.session().to_path_buf();
        let inflight = self.inflight().clone();
        Box::pin(async move {
            let outcome = run_shell(&workdir, &shell, timeout_s, &inflight, &session, true)
                .await
                .map_err(|error| crate::sandbox::SandboxError::Local(error.to_string()))?;
            Ok(sandbox_exec_result(outcome))
        })
    }

    fn execute_until(
        &self,
        shell: String,
        timeout_s: u32,
        stop_on: Vec<String>,
        hang_s: Option<u32>,
    ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<crate::sandbox::ExecResult>>
    {
        let workdir = self.workdir().to_path_buf();
        let session = self.session().to_path_buf();
        let inflight = self.inflight().clone();
        Box::pin(async move {
            let outcome = run_shell_watch(
                &workdir, &shell, timeout_s, &stop_on, hang_s, &inflight, &session,
            )
            .await
            .map_err(|error| crate::sandbox::SandboxError::Local(error.to_string()))?;
            Ok(sandbox_exec_result(outcome))
        })
    }

    fn execute_stream(
        &self,
        shell: String,
        timeout_s: u32,
        hang_s: Option<u32>,
    ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<crate::sandbox::CommandStream>>
    {
        let workdir = self.workdir().to_path_buf();
        let session = self.session().to_path_buf();
        let inflight = self.inflight().clone();
        Box::pin(async move {
            run_shell_stream(&workdir, &shell, timeout_s, hang_s, &inflight, &session)
                .await
                .map_err(|error| crate::sandbox::SandboxError::Local(error.to_string()))
        })
    }

    fn execute_many(
        &self,
        commands: Vec<crate::sandbox::Command>,
    ) -> crate::sandbox::BoxFuture<'_, Vec<crate::sandbox::SandboxResult<crate::sandbox::ExecResult>>>
    {
        let workdir = self.workdir().to_path_buf();
        let session = self.session().to_path_buf();
        let inflight = self.inflight().clone();
        let count = commands.len();
        Box::pin(async move {
            // The same shape a single `execute` had before the seam: all commands start together,
            // results are returned in input order, and one command's failure is its own slot.
            let mut set = tokio::task::JoinSet::new();
            for (index, command) in commands.into_iter().enumerate() {
                let workdir = workdir.clone();
                let session = session.clone();
                let inflight = inflight.clone();
                set.spawn(async move {
                    let result = run_shell(
                        &workdir,
                        &command.shell,
                        command.timeout_s,
                        &inflight,
                        &session,
                        false,
                    )
                    .await
                    .map(sandbox_exec_result)
                    .map_err(|error| crate::sandbox::SandboxError::Local(error.to_string()));
                    (index, result)
                });
            }
            let mut slots: Vec<Option<crate::sandbox::SandboxResult<crate::sandbox::ExecResult>>> =
                (0..count).map(|_| None).collect();
            while let Some(joined) = set.join_next().await {
                if let Ok((index, result)) = joined {
                    slots[index] = Some(result);
                }
            }
            slots
                .into_iter()
                .map(|slot| {
                    slot.unwrap_or_else(|| {
                        Err(crate::sandbox::SandboxError::Local(
                            "the command task failed".to_string(),
                        ))
                    })
                })
                .collect()
        })
    }

    fn spawn(
        &self,
        _spec: crate::sandbox::SpawnSpec,
    ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<crate::sandbox::Task>> {
        local_tasks_not_routed("spawn")
    }

    fn poll(
        &self,
        _id: u32,
    ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<crate::sandbox::TaskState>>
    {
        local_tasks_not_routed("poll")
    }

    fn wait(
        &self,
        _id: u32,
        _timeout_s: u32,
    ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<crate::sandbox::TaskState>>
    {
        local_tasks_not_routed("wait")
    }

    fn cancel(
        &self,
        _id: u32,
    ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<crate::sandbox::TaskState>>
    {
        local_tasks_not_routed("cancel")
    }

    fn all(
        &self,
    ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<Vec<crate::sandbox::Task>>>
    {
        local_tasks_not_routed("all")
    }

    fn cancel_session(
        &self,
    ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<usize>> {
        // What the in-process teardown does for foreground commands. Background jobs are not
        // this backend's: `Tasks::stop_all` owns them in local mode, and a remote session's
        // `cancel_session` handles both (see `stop_sandbox_session`).
        let known = self.inflight().known();
        self.inflight().kill_own();
        Box::pin(async move { Ok(known.len()) })
    }

    fn ping(
        &self,
    ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<crate::sandbox::ServerInfo>>
    {
        let session = if self.session().as_os_str().is_empty() {
            None
        } else {
            Some(self.session().display().to_string())
        };
        let info = crate::sandbox::ServerInfo {
            version: crate::sandbox::protocol::VERSION,
            transport: "local".to_string(),
            session,
            // There is no separate process to have an uptime; `doctor` prints 0 for `local`.
            uptime_ms: 0,
        };
        Box::pin(async move { Ok(info) })
    }

    fn label(&self) -> &'static str {
        "local"
    }
}

impl bindings::limes::agent::memory::Host for HostState {
    fn read(&mut self) -> String {
        // Read the canonical `memory/transcript.json` fresh every call: a command may have
        // edited `$LIMES_TRANSCRIPT` (the same path) since the last turn, and the model's
        // edit wins. `prepare_transcript` adopted any pre-M2 file at run start, so there is
        // no second source of truth to fall back to.
        let p = messages_path(&self.session);
        if !p.exists() {
            return String::new();
        }
        fs::read_to_string(p).unwrap_or_default()
    }

    fn write(&mut self, transcript: String) -> Result<(), String> {
        let p = messages_path(&self.session);
        let dir = p.parent().unwrap_or(&self.session);
        fs::create_dir_all(dir).map_err(|e| e.to_string())?;
        // tmp+rename inside the memory directory: same filesystem as the target (rename is
        // atomic), and a deployment binds the directory — never the file — so the replaced
        // inode is still the one every container opens by name.
        let tmp = p.with_extension("json.tmp");
        fs::write(&tmp, transcript).map_err(|e| e.to_string())?;
        fs::rename(&tmp, &p).map_err(|e| e.to_string())?;
        if let Err(error) = crate::journal::write_checkpoint_with(
            &self.session,
            &self.task,
            serde_json::json!({
                "turns": self.turns,
                "costMicros": self.usage.cost_micros,
                "budgetLimitMicros": self.budget.limit_micros(),
                "inboxOffset": self.inbox_offset,
                "workspace": self.workdir.display().to_string(),
            }),
        ) {
            eprintln!("limes: could not write checkpoint: {error}");
        }
        Ok(())
    }
}

impl bindings::limes::agent::state::Host for HostState {
    /// The bounds this run was started with.
    fn settings(&mut self) -> SettingsSnapshot {
        self.settings.clone()
    }

    /// What this run has spent so far, as the provider reported it.
    fn usage(&mut self) -> UsageSnapshot {
        let mut usage = self.usage.clone();
        usage.elapsed_ms = self.started.elapsed().as_millis() as u64;
        usage.last_input_tokens = self.last_input_tokens;
        // Cost is the tree's, because that is the number the ceiling is measured against;
        // tokens stay this agent's, because they are what this agent's context is made of.
        usage.cost_micros = self.budget.spent_micros();
        usage
    }
}

// The async interfaces still have a marker `Host` trait that the projection (`HasSelf`)
// must satisfy; the real work is in `HostWithStore` below.
impl bindings::limes::agent::control::Host for HostState {}
impl bindings::limes::agent::llm::Host for HostState {}

// ---- asynchronous imports ------------------------------------------------------------

impl bindings::limes::agent::control::HostWithStore<HostState> for HasSelf<HostState> {
    /// Park this coroutine until the human writes a line, or the deadline expires.
    ///
    /// The wait is the host's: it sleeps in the async runtime, so a session sitting on this
    /// call costs no thread and no guest time. `none` is a normal answer, not an error.
    fn recv(
        accessor: &Accessor<HostState, Self>,
        timeout_s: u32,
    ) -> impl std::future::Future<Output = Option<String>> + Send {
        let session = accessor.with(|mut access| access.data_mut().session.clone());
        async move {
            if std::env::var_os("LIMES_DEBUG_INBOX").is_some() {
                eprintln!("limes: control.recv start timeout={timeout_s}s");
            }
            let deadline = Instant::now() + std::time::Duration::from_secs(timeout_s.max(1) as u64);
            loop {
                // Resolve the human's surface on every pass, not once at session start: a
                // tool that writes `<session>/human/inbox.jsonl` may create it while we are
                // already parked here, and a legacy inbox must stop being read the moment the
                // new one exists. Offsets belong to a file, so moving resets them.
                let inbox = session_inbox(&session);
                // The offset is the end of the line in the inbox file; the journal records the
                // delivered line itself (its length and digest) before the guest sees it.
                let delivered = accessor.with(|mut access| {
                    let state = access.data_mut();
                    if state.inbox != inbox {
                        state.inbox = inbox.clone();
                        state.inbox_offset = 0;
                    }
                    // One line per call, and only that line's bytes leave the offset behind:
                    // a burst of three messages takes three calls, in order, instead of
                    // delivering the first and skipping the rest.
                    let mut offset = state.inbox_offset;
                    let line = drain_inbox_line(&inbox, &mut offset);
                    state.inbox_offset = offset;
                    line.map(|line| (line, offset, state.journal.clone()))
                });
                if std::env::var_os("LIMES_DEBUG_INBOX").is_some() && delivered.is_some() {
                    eprintln!("limes: control.recv got 1 line");
                }
                if let Some((line, offset, journal)) = delivered {
                    // A fact, before the guest can act on the message. A failed append is
                    // loud (Journal::append reports it) but never drops the message:
                    // delivery stays at-least-once.
                    if let Some(journal) = journal.as_ref() {
                        journal.append(
                            "human.message",
                            serde_json::json!({
                                "offset": offset,
                                "bytes": line.len() as u64,
                                "sha256": crate::exec_log::sha256_hex(&line),
                                "preview": line.chars().take(200).collect::<String>(),
                            }),
                        );
                    }
                    return Some(line);
                }
                if Instant::now() >= deadline {
                    return None;
                }
                tokio::time::sleep(std::time::Duration::from_millis(50)).await;
            }
        }
    }
}

/// Resolves on SIGINT or SIGTERM, so a run can record that it was interrupted.
async fn shutdown_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{signal, SignalKind};
        if let Ok(mut term) = signal(SignalKind::terminate()) {
            tokio::select! {
                _ = tokio::signal::ctrl_c() => (),
                _ = term.recv() => (),
            }
        } else {
            let _ = tokio::signal::ctrl_c().await;
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

/// Tell a non-local sandbox that the session is over.
///
/// A remote backend's command process groups belong to the provider, not to this process's
/// `Inflight` registry, so "stop everything this session started" has to be requested from the
/// backend (`cancel_session`). Best effort: if the backend is already gone its groups are too,
/// and the session is ending regardless — but the warning is loud, because a silent failure
/// would leave an operator with no way to know commands outlived the session.
async fn stop_sandbox_session(sandbox: std::sync::Arc<dyn crate::sandbox::Sandbox>) {
    if sandbox.label() == "local" {
        return;
    }
    match sandbox.cancel_session().await {
        Ok(_) => {}
        // A backend with no session lifecycle answers `unsupported`; there is nothing it
        // could be leaking, so both coded and plain shapes are silent, not failures.
        Err(crate::sandbox::SandboxError::Wire(wire))
            if wire.code == crate::sandbox::protocol::ErrorCode::Unsupported => {}
        Err(crate::sandbox::SandboxError::Unsupported(_)) => {}
        Err(error) => eprintln!(
            "limes: could not stop the sandbox's processes: {}",
            error.to_wit_string()
        ),
    }
}

/// Stop a session's remote work when the person asks, for as long as the session runs.
///
/// Local mode needs no counterpart: every command starts its own `watch_for_stop` watcher,
/// because its process group is in this process. For a remote backend the groups belong to the
/// provider, so only a session-wide watcher can turn the person's SIGUSR1 into
/// `session_cancel` — which kills the in-flight command *and* every background task.
///
/// `base` is the counter value when the watcher starts, so a request that predates the session
/// is not replayed on startup. After a cancel the watcher keeps watching: a second stop during
/// a later command must work, exactly as the per-command watchers do in local mode.
///
/// Dropping the guard aborts the watcher, so every exit path (done, failed, interrupted) ends
/// it; a process that kept counting would cancel the next session's work by accident.
struct RemoteStopWatch(Option<tokio::task::JoinHandle<()>>);

impl RemoteStopWatch {
    fn start(sandbox: std::sync::Arc<dyn crate::sandbox::Sandbox>) -> Self {
        if sandbox.label() == "local" {
            return Self(None);
        }
        let base = human_stop_base();
        let task = tokio::spawn(async move {
            let mut seen = base;
            loop {
                tokio::time::sleep(Duration::from_millis(100)).await;
                let now = human_stop_base();
                if now == seen {
                    continue;
                }
                seen = now;
                // Best effort, but not silent about a real failure. A backend with no session
                // lifecycle yet answers `unsupported`; it has nothing it could be leaking.
                match sandbox.cancel_session().await {
                    Ok(_) => {}
                    Err(crate::sandbox::SandboxError::Wire(wire))
                        if wire.code == crate::sandbox::protocol::ErrorCode::Unsupported => {}
                    Err(crate::sandbox::SandboxError::Unsupported(_)) => {}
                    Err(error) => eprintln!(
                        "limes: could not stop the sandbox's work: {}",
                        error.to_wit_string()
                    ),
                }
            }
        });
        Self(Some(task))
    }
}

impl Drop for RemoteStopWatch {
    fn drop(&mut self) {
        if let Some(task) = self.0.take() {
            task.abort();
        }
    }
}

/// Kill and reap anything that calls itself our child but belongs to no command.
///
/// The known set is read fresh in each round under `reaper::SPAWN_LOCK`, so a command that
/// is being spawned concurrently is never mistaken for a stray.
async fn sweep_with(inflight: &Inflight) {
    if std::env::var_os("LIMES_SWEEP_DEBUG").is_some() {
        eprintln!(
            "limes: sweep debug mode={} children={} known={:?}",
            crate::reaper::mode(),
            crate::reaper::child_count(),
            known_groups(inflight)
        );
        for line in crate::reaper::describe_children() {
            eprintln!("limes:   child {line}");
        }
    }
    let swept = crate::reaper::sweep_dynamic(|| known_groups(inflight)).await;
    // Reaping a zombie is bookkeeping; killing something is news.
    if swept.killed > 0 {
        eprintln!(
            "limes: reclaimed {} stray process(es), reaped {}",
            swept.killed, swept.reaped
        );
    }
}

// ---------------------------------------------------------------------------
// Background tasks: the local table and the remote provider
// ---------------------------------------------------------------------------

/// The namespace bit that marks a WIT task id as owned by a remote provider rather than by
/// this process's task table.
///
/// Local ids come from a table bounded by `LIMES_MAX_TASKS` (`KEEP` = 16 finished records),
/// and a provider's ids also start at 1, so moving its ids into their own namespace — this bit
/// set — makes a collision impossible from either side. The guest sees one id space; only the
/// host knows which table an id addresses.
///
/// Bit 30, not bit 31: the guest parses this id out of JSON as an `Int32`
/// (`kernel/src/wire.mbt`) and saturates anything above `2^31 - 1`, so a bit-31 id would reach
/// the host as `Int32::MAX` and every `poll` would be "unknown task". `0x4000_0000` keeps the
/// mapped id inside positive `Int32` while staying far above any local table id.
pub const REMOTE_TASK_BIT: u32 = 0x4000_0000;

/// Addressable background tasks that live in a remote provider, by the id the guest was given.
///
/// Process-local on purpose. The provider may outlive this host, but a `task-id` is a handle
/// into *this* run: after a restart the map is empty, so an old remote id is "unknown task"
/// rather than a handle to somebody else's command. The local table has the same policy, and
/// starts empty on a resume too (`tasks.rs`).
pub type RemoteTaskMap = std::sync::Arc<std::sync::Mutex<HashMap<u32, RemoteTask>>>;

/// One remote shell task: the provider's id and what the guest reads back.
#[derive(Debug, Clone)]
pub struct RemoteTask {
    /// The backend's id, without [`REMOTE_TASK_BIT`].
    pub remote_id: u32,
    /// What the handle says: `shell` for every entry in this map (agents never leave here).
    pub kind: crate::sandbox::TaskKind,
    /// The backend's log path, exactly as it answered; the host never reads it.
    pub at: String,
}

/// Move a provider id into the WIT id namespace.
///
/// A backend id that already uses the namespace bit cannot be mapped without aliasing a local
/// id, so it is refused instead of wrapped or truncated.
fn remote_wit_id(remote_id: u32) -> Result<u32, String> {
    if remote_id & REMOTE_TASK_BIT != 0 {
        return Err(format!(
            "sandbox task id {remote_id} does not fit the remote id namespace (the namespace bit is set)"
        ));
    }
    Ok(remote_id | REMOTE_TASK_BIT)
}

/// Does this WIT id address a task that lives in a remote provider?
fn is_remote_task_id(id: u32) -> bool {
    id & REMOTE_TASK_BIT != 0
}

/// The provider's own id for a WIT id in the remote namespace.
fn remote_task_id(id: u32) -> u32 {
    id & !REMOTE_TASK_BIT
}

/// "Unknown task" for an id this process never registered.
///
/// Worded like `tasks.rs`'s error, plus the extra remote-specific way an id can be unknown: a
/// handle from a previous run can never be replayed, because the map that translated it lived
/// in that process.
fn unknown_remote_task(id: u32) -> String {
    format!(
        "unknown task {id} (no remote record of it in this session: it was never started here, \
         or it was started by an earlier run — a remote task handle cannot be replayed)"
    )
}

/// Lock the translation table, recovering from a poisoned lock.
///
/// One panicked host call must not make every later `work.*` call fail; the map holds an
/// insert-at-most-once translation, so the data is consistent whichever call panicked.
fn lock_remote_tasks(map: &RemoteTaskMap) -> std::sync::MutexGuard<'_, HashMap<u32, RemoteTask>> {
    map.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// The WIT shape of a kind the backend reported.
fn abi_task_kind(kind: crate::sandbox::TaskKind) -> abi::TaskKind {
    match kind {
        crate::sandbox::TaskKind::Shell => abi::TaskKind::Shell,
        crate::sandbox::TaskKind::Agent => abi::TaskKind::Agent,
    }
}

/// The WIT shape of a state the backend reported.
fn abi_task_state(state: crate::sandbox::TaskState) -> abi::TaskState {
    match state {
        crate::sandbox::TaskState::Running => abi::TaskState::Running,
        crate::sandbox::TaskState::Done { exit_code, output } => {
            abi::TaskState::Done(abi::TaskResult { exit_code, output })
        }
        crate::sandbox::TaskState::Cancelled => abi::TaskState::Cancelled,
        crate::sandbox::TaskState::Failed(message) => abi::TaskState::Failed(message),
    }
}

/// The WIT handle for a remote task, under its mapped id.
fn abi_task_from_remote(task: crate::sandbox::Task, wit_id: u32) -> abi::Task {
    abi::Task {
        id: wit_id,
        kind: abi_task_kind(task.kind),
        state: abi_task_state(task.state),
        at: task.at,
    }
}

/// Translate a backend error into the guest's string, naming an unknown id the same way the
/// local table does. A coded `not-found` can only mean the backend lost the task (or
/// restarted), which from this session's point of view is exactly an unknown handle.
fn remote_error(wit_id: u32, error: crate::sandbox::SandboxError) -> String {
    match &error {
        crate::sandbox::SandboxError::Wire(wire)
            if wire.code == crate::sandbox::protocol::ErrorCode::NotFound =>
        {
            unknown_remote_task(wit_id)
        }
        _ => error.to_wit_string(),
    }
}

/// Remember a remote handle and answer the guest with its mapped id.
fn register_remote_task(
    remote_tasks: &RemoteTaskMap,
    task: crate::sandbox::Task,
) -> Result<abi::Task, String> {
    if task.kind != crate::sandbox::TaskKind::Shell {
        return Err(format!(
            "the sandbox answered a {} task to a shell spawn",
            task.kind.as_str()
        ));
    }
    let wit_id = remote_wit_id(task.id)?;
    lock_remote_tasks(remote_tasks).insert(
        wit_id,
        RemoteTask {
            remote_id: task.id,
            kind: task.kind,
            at: task.at.clone(),
        },
    );
    Ok(abi_task_from_remote(task, wit_id))
}

/// A remote shell task's `workdir` must be an absolute path in the provider's sandbox: the
/// host has no provider workdir to resolve a relative path against and creates nothing
/// there. Sandbox paths are POSIX (the OpenSandbox backend requires a leading `/`), so this
/// checks `/` rather than the host OS's `Path::is_absolute`; whitespace is trimmed like local
/// task workdirs. Local shell tasks keep relative/inside-workdir resolution.
fn remote_shell_workdir(workdir: Option<&str>) -> Result<Option<String>, String> {
    let Some(raw) = workdir.map(str::trim).filter(|value| !value.is_empty()) else {
        return Ok(None);
    };
    if !raw.starts_with('/') {
        return Err(
            "a remote shell task's workdir must be an absolute path in the sandbox".to_string(),
        );
    }
    Ok(Some(raw.to_string()))
}

/// The remote half of `work.spawn`: one `bash -lc` in the provider's sandbox, no harness.
/// A task `workdir` is handed to the provider as `cwd` (the OpenSandbox backend passes it on;
/// a provider that ignores `cwd` keeps its session workdir — see `sandbox.rs` mismatch 3).
async fn spawn_remote_shell(
    sandbox: std::sync::Arc<dyn crate::sandbox::Sandbox>,
    remote_tasks: RemoteTaskMap,
    exec_log: std::sync::Arc<crate::exec_log::ExecLog>,
    workdir: PathBuf,
    task_workdir: Option<String>,
    spec: String,
    timeout_s: u32,
) -> Result<abi::Task, String> {
    let mut request = crate::sandbox::SpawnSpec::shell(spec.clone(), timeout_s);
    request.workdir = task_workdir;
    let task = sandbox
        .spawn(request)
        .await
        .map_err(|error| error.to_wit_string())?;
    // `at` from here on is the backend's log path; the host exposes it as-is and never reads
    // it (the two containers need not share that directory).
    let handle = register_remote_task(&remote_tasks, task)?;
    // The same record local mode writes for a background command. The exit code is not known
    // yet — the guest reads it from the handle, not from this record.
    exec_log.record(&crate::exec_log::Entry {
        kind: "background",
        shell: spec,
        workdir: workdir.display().to_string(),
        exit: None,
        duration_ms: 0,
        truncated: false,
        stopped_early: false,
    });
    Ok(handle)
}

/// Look up the backend id behind a WIT id, or fail like the local table does for an id it
/// never saw.
fn lookup_remote_task(remote_tasks: &RemoteTaskMap, wit_id: u32) -> Result<RemoteTask, String> {
    let remote = lock_remote_tasks(remote_tasks)
        .get(&wit_id)
        .cloned()
        .ok_or_else(|| unknown_remote_task(wit_id))?;
    debug_assert_eq!(
        remote.remote_id,
        remote_task_id(wit_id),
        "the map key and the backend id must agree"
    );
    Ok(remote)
}

/// `work.poll` for a remote handle.
async fn remote_poll(
    sandbox: std::sync::Arc<dyn crate::sandbox::Sandbox>,
    remote_tasks: RemoteTaskMap,
    wit_id: u32,
) -> Result<abi::TaskState, String> {
    let remote = lookup_remote_task(&remote_tasks, wit_id)?;
    sandbox
        .poll(remote.remote_id)
        .await
        .map(abi_task_state)
        .map_err(|error| remote_error(wit_id, error))
}

/// `work.wait` for a remote handle: the caller's timeout is the backend's (`Running` on
/// expiry), so it is passed through unchanged.
async fn remote_wait(
    sandbox: std::sync::Arc<dyn crate::sandbox::Sandbox>,
    remote_tasks: RemoteTaskMap,
    wit_id: u32,
    timeout_s: u32,
) -> Result<abi::TaskState, String> {
    let remote = lookup_remote_task(&remote_tasks, wit_id)?;
    sandbox
        .wait(remote.remote_id, timeout_s)
        .await
        .map(abi_task_state)
        .map_err(|error| remote_error(wit_id, error))
}

/// `work.cancel` for a remote handle: kills the backend's process group.
async fn remote_cancel(
    sandbox: std::sync::Arc<dyn crate::sandbox::Sandbox>,
    remote_tasks: RemoteTaskMap,
    wit_id: u32,
) -> Result<abi::TaskState, String> {
    let remote = lookup_remote_task(&remote_tasks, wit_id)?;
    sandbox
        .cancel(remote.remote_id)
        .await
        .map(abi_task_state)
        .map_err(|error| remote_error(wit_id, error))
}

/// `work.all` for the remote half: the backend's tasks, mapped into the WIT namespace.
///
/// Only handles this process registered are included. A backend that still owns a previous
/// host's tasks must not hand the guest an id that `poll` would refuse, so the map is the
/// filter. Best effort: an unreachable backend leaves the local table's answer (the caller
/// merges this with it) instead of failing the whole listing.
async fn remote_all(
    sandbox: std::sync::Arc<dyn crate::sandbox::Sandbox>,
    remote_tasks: RemoteTaskMap,
) -> Vec<abi::Task> {
    let tasks = match sandbox.all().await {
        Ok(tasks) => tasks,
        Err(error) => {
            eprintln!(
                "limes: could not list the sandbox's tasks: {}",
                error.to_wit_string()
            );
            return Vec::new();
        }
    };
    let known = lock_remote_tasks(&remote_tasks);
    tasks
        .into_iter()
        .filter_map(|task| {
            let wit_id = remote_wit_id(task.id).ok()?;
            let record = known.get(&wit_id)?;
            let mut handle = abi_task_from_remote(task, wit_id);
            // The path recorded at spawn is what the guest was told; it does not change.
            handle.at = record.at.clone();
            Some(handle)
        })
        .collect()
}

impl bindings::limes::agent::work::Host for HostState {}

// ---------------------------------------------------------------------------
// Streaming commands: the pump task and the host stream producer
// ---------------------------------------------------------------------------

/// Everything the streaming pump needs to record one command's outcome after the host call
/// that started it has returned.
struct StreamPumpContext {
    call_id: String,
    shell: String,
    workdir: PathBuf,
    session: PathBuf,
    exec_log: std::sync::Arc<crate::exec_log::ExecLog>,
    journal: Option<std::sync::Arc<crate::journal::Journal>>,
    /// The backend label, so a remote kill can be relabelled as the human's stop.
    backend: &'static str,
    /// The human-stop counter value when the command started.
    stop_base: u64,
    started: Instant,
    /// The session's in-flight registry, so the pump can sweep `setsid` escapees after the
    /// command ends. `None` only in unit tests, where several sessions share one process and
    /// a sweep would kill another test's command.
    inflight: Option<Inflight>,
    live: Option<LiveLogGuard>,
}

/// How a streaming command ended, as the pump sees it.
enum StreamTerminal {
    Finished(crate::sandbox::ExecResult),
    Failed(String),
    /// The backend's event channel closed without a terminal event and the reader did not
    /// drop; the host lost the command after starting it.
    Closed,
    /// The reader dropped and the backend closed without a terminal event; the pump
    /// synthesises the reader-stopped result from the chunks it saw.
    Stopped,
}

/// The group ids deliberately running in this process's tree, for the escapee sweep.
fn known_groups(inflight: &Inflight) -> std::collections::HashSet<i32> {
    let mut known: std::collections::HashSet<i32> = inflight.known_tree().into_iter().collect();
    known.remove(&0);
    known
}

/// Consume a backend [`CommandStream`], forward events to the guest, and record the outcome.
///
/// Runs as its own task so it can outlive the host future that handed the stream to the guest:
/// a dropped reader cancels the backend through [`CommandStream::cancel`] and the pump still
/// waits for the terminal result, records `exec.jsonl`, the journal fact and
/// `last-command.txt`, removes the live log and sweeps escapees. The terminal event is sent
/// only after all of that is written, so a guest that has seen the result can rely on the
/// host's record already being on disk.
async fn pump_command_stream(
    mut stream: crate::sandbox::CommandStream,
    events_tx: tokio::sync::mpsc::UnboundedSender<abi::ExecEvent>,
    mut cancel_rx: tokio::sync::watch::Receiver<bool>,
    mut ctx: StreamPumpContext,
) {
    let cap = max_output_bytes();
    let mut text = String::new();
    let mut truncated = false;
    let mut cancelled = false;
    let terminal = loop {
        if cancelled {
            // Stop forwarding chunks; keep reading for the terminal event so the backend's
            // kill is recorded with its real exit code and output.
            match stream.recv().await {
                Some(crate::sandbox::StreamMsg::Finished(result)) => {
                    break StreamTerminal::Finished(result)
                }
                Some(crate::sandbox::StreamMsg::Failed(message)) => {
                    break StreamTerminal::Failed(message)
                }
                Some(crate::sandbox::StreamMsg::Chunk(_)) => continue,
                None => break StreamTerminal::Stopped,
            }
        } else {
            tokio::select! {
                message = stream.recv() => match message {
                    Some(crate::sandbox::StreamMsg::Chunk(chunk)) => {
                        if !chunk.is_empty() {
                            text.push_str(&chunk);
                            truncated |= trim_tail(&mut text, cap);
                            if let Some(live) = ctx.live.as_ref() {
                                live_log_append(&live.path, &chunk);
                            }
                        }
                        if events_tx.send(abi::ExecEvent::Chunk(chunk)).is_err() {
                            // The guest dropped the stream (or its reader): stop the command.
                            cancelled = true;
                            stream.cancel();
                        }
                    }
                    Some(crate::sandbox::StreamMsg::Finished(result)) => {
                        break StreamTerminal::Finished(result)
                    }
                    Some(crate::sandbox::StreamMsg::Failed(message)) => {
                        break StreamTerminal::Failed(message)
                    }
                    None => break StreamTerminal::Closed,
                },
                changed = cancel_rx.changed() => {
                    if changed.is_err() || *cancel_rx.borrow() {
                        cancelled = true;
                        stream.cancel();
                    }
                }
            }
        }
    };

    let duration_ms = ctx.started.elapsed().as_millis() as u64;
    let (exit, output, stopped_early, truncated_result, failure): (
        Option<u32>,
        String,
        bool,
        bool,
        Option<String>,
    ) = match terminal {
        StreamTerminal::Finished(result) => {
            let result = apply_human_stop(result, ctx.backend, ctx.stop_base);
            (
                Some(result.exit_code),
                result.output,
                result.stopped_early,
                result.truncated,
                None,
            )
        }
        StreamTerminal::Failed(message) => {
            let mut shown = std::mem::take(&mut text);
            if truncated {
                shown.push_str(&truncation_marker(cap));
            }
            (None, shown, false, truncated, Some(message))
        }
        StreamTerminal::Closed => {
            let mut shown = std::mem::take(&mut text);
            if truncated {
                shown.push_str(&truncation_marker(cap));
            }
            (
                None,
                shown,
                false,
                truncated,
                Some("the command stream ended without a result".to_string()),
            )
        }
        StreamTerminal::Stopped => {
            let mut shown = std::mem::take(&mut text);
            if truncated {
                shown.push_str(&truncation_marker(cap));
            }
            shown.push_str("\n[stopped early: the reader stopped reading]");
            (Some(124), shown, true, truncated, None)
        }
    };

    ctx.exec_log.record(&crate::exec_log::Entry {
        kind: "exec",
        shell: ctx.shell.clone(),
        workdir: ctx.workdir.display().to_string(),
        exit: exit.map(|code| code as i32),
        duration_ms,
        truncated: truncated_result,
        stopped_early,
    });
    if let Some(journal) = ctx.journal.as_ref() {
        let mut event = serde_json::json!({
            "call_id": ctx.call_id,
            "status": if failure.is_some() {
                "failed"
            } else if exit == Some(0) {
                "succeeded"
            } else {
                "failed"
            },
            "duration_ms": duration_ms,
            "stopped_early": stopped_early,
            "truncated": truncated_result,
            "output_preview": output.chars().take(2048).collect::<String>(),
            "stream": true,
        });
        if let Some(message) = &failure {
            event["error"] = serde_json::json!(message);
        } else {
            event["exit_code"] = serde_json::json!(exit.unwrap_or(124));
        }
        journal.append("command.finished", event);
    }
    let _ = fs::create_dir_all(ctx.session.join("log"));
    if let Ok(mut f) = fs::File::create(ctx.session.join("log").join("last-command.txt")) {
        use std::io::Write;
        let _ = writeln!(f, "$ {}\n{}", ctx.shell, output);
        if let Some(message) = &failure {
            let _ = writeln!(f, "[harness] the command failed: {message}");
        }
    }
    // Remove the live log before the terminal event, so a tail sees the command as ended.
    ctx.live.take();
    if let Some(inflight) = ctx.inflight.as_ref() {
        sweep_with(inflight).await;
    }

    let event = match failure {
        Some(message) => abi::ExecEvent::Failed(message),
        None => abi::ExecEvent::Finished(abi::ExecResult {
            exit_code: exit.unwrap_or(124),
            output,
            stopped_early,
        }),
    };
    let _ = events_tx.send(event);
}

/// The host-owned producer behind `work.execute-stream`.
///
/// One event per `poll_produce`: chunks return `Completed`, the terminal `finished`/`failed`
/// event returns `Dropped` (it is delivered with that same read, then the stream ends).
/// `finish=true` (the guest cancelled a pending read) cancels the pump and answers
/// `Cancelled`; dropping the producer on a guest `stream.drop()` cancels the pump too.
struct ExecStreamProducer {
    rx: tokio::sync::mpsc::UnboundedReceiver<abi::ExecEvent>,
    cancel: tokio::sync::watch::Sender<bool>,
    /// A terminal event was delivered (or the channel closed); the stream is over.
    done: bool,
}

impl Drop for ExecStreamProducer {
    fn drop(&mut self) {
        let _ = self.cancel.send(true);
    }
}

impl wasmtime::component::StreamProducer<HostState> for ExecStreamProducer {
    type Item = abi::ExecEvent;
    type Buffer = wasmtime::component::VecBuffer<abi::ExecEvent>;

    fn poll_produce<'a>(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        _store: wasmtime::StoreContextMut<'a, HostState>,
        mut destination: wasmtime::component::Destination<'a, Self::Item, Self::Buffer>,
        finish: bool,
    ) -> std::task::Poll<wasmtime::Result<wasmtime::component::StreamResult>> {
        let this = self.get_mut();
        if finish {
            let _ = this.cancel.send(true);
            return std::task::Poll::Ready(Ok(wasmtime::component::StreamResult::Cancelled));
        }
        if this.done {
            return std::task::Poll::Ready(Ok(wasmtime::component::StreamResult::Dropped));
        }
        match this.rx.poll_recv(cx) {
            std::task::Poll::Pending => std::task::Poll::Pending,
            std::task::Poll::Ready(None) => {
                this.done = true;
                std::task::Poll::Ready(Ok(wasmtime::component::StreamResult::Dropped))
            }
            std::task::Poll::Ready(Some(event)) => {
                let terminal = matches!(
                    event,
                    abi::ExecEvent::Finished(_) | abi::ExecEvent::Failed(_)
                );
                destination.set_buffer(wasmtime::component::VecBuffer::from(vec![event]));
                if terminal {
                    this.done = true;
                    std::task::Poll::Ready(Ok(wasmtime::component::StreamResult::Dropped))
                } else {
                    std::task::Poll::Ready(Ok(wasmtime::component::StreamResult::Completed))
                }
            }
        }
    }
}

impl bindings::limes::agent::work::HostWithStore<HostState> for HasSelf<HostState> {
    fn spawn(
        accessor: &Accessor<HostState, Self>,
        kind: bindings::limes::agent::work::TaskKind,
        spec: String,
        timeout_s: Option<u32>,
        workdir: Option<String>,
        harness: Option<String>,
    ) -> impl std::future::Future<Output = Result<bindings::limes::agent::work::Task, String>> + Send
    {
        /// Where one spawn goes: a remote provider (shell task) or the in-process table.
        enum Plan {
            Local(Result<abi::Task, String>),
            Remote {
                sandbox: std::sync::Arc<dyn crate::sandbox::Sandbox>,
                remote_tasks: RemoteTaskMap,
                exec_log: std::sync::Arc<crate::exec_log::ExecLog>,
                workdir: PathBuf,
                task_workdir: Option<String>,
                spec: String,
                timeout_s: u32,
            },
        }
        let task_journal = accessor.with(|mut access| access.data_mut().journal.clone());
        let terminal_seen = accessor.with(|mut access| access.data_mut().journaled_tasks.clone());
        let call_id = crate::journal::new_call_id("task");
        let kind_label = match kind {
            abi::TaskKind::Shell => "shell",
            abi::TaskKind::Agent => "agent",
        };
        if let Some(journal) = task_journal.as_ref() {
            journal.append(
                "task.requested",
                serde_json::json!({
                    "call_id": call_id,
                    "kind": kind_label,
                    "label": spec.chars().take(512).collect::<String>(),
                    "timeout_s": timeout_s,
                    "workdir": workdir.clone(),
                    "harness": harness,
                }),
            );
        }
        // The backend is chosen, and every value the remote path needs is cloned out, before
        // anything awaits: the store cannot be borrowed across a suspension point.
        let plan = accessor.with(|mut access| -> Plan {
            let state = access.data_mut();
            if matches!(kind, abi::TaskKind::Shell) && harness.is_some() {
                return Plan::Local(Err(
                    "a shell task has no harness of its own; drop the field".to_string(),
                ));
            }
            // An `agent` task is a wasm component this process drives, whichever backend runs
            // its commands; only a shell task can be handed to a remote provider.
            if matches!(kind, abi::TaskKind::Shell) && state.sandbox.label() != "local" {
                let task_workdir = match remote_shell_workdir(workdir.as_deref()) {
                    Ok(dir) => dir,
                    Err(error) => return Plan::Local(Err(error)),
                };
                return Plan::Remote {
                    sandbox: state.sandbox.clone(),
                    remote_tasks: state.remote_tasks.clone(),
                    exec_log: state.exec_log.clone(),
                    workdir: state.workdir.clone(),
                    task_workdir,
                    spec,
                    timeout_s: timeout_s.unwrap_or(120),
                };
            }
            let Some(tasks) = state.tasks.clone() else {
                return Plan::Local(Err("this session has no task table".to_string()));
            };
            Plan::Local(match kind {
                abi::TaskKind::Shell => {
                    let spawn_workdir = match
                        resolve_task_workdir(&state.workdir, workdir.as_deref())
                    {
                        Ok(dir) => dir,
                        Err(error) => return Plan::Local(Err(error)),
                    };
                    let spawned = tasks.spawn_shell(
                        spec.clone(),
                        timeout_s.unwrap_or(120),
                        state.session.clone(),
                        spawn_workdir.clone(),
                    );
                    if spawned.is_ok() {
                        state.exec_log.record(&crate::exec_log::Entry {
                            kind: "background",
                            shell: spec,
                            workdir: spawn_workdir.display().to_string(),
                            exit: None,
                            duration_ms: 0,
                            truncated: false,
                            stopped_early: false,
                        });
                    }
                    spawned
                }
                abi::TaskKind::Agent => {
                    if !state.settings.subagents {
                        // Keep the switch's name out of the transcript: the model cannot set
                        // it, and an operator reads it from `doctor` instead.
                        return Plan::Local(Err(
                            "sub-agents are not available in this session".to_string(),
                        ));
                    }
                    let depth = state.depth;
                    let parent_workdir = state.workdir.clone();
                    let session_id = state.session_id.clone();
                    let Some(harness) = harness else {
                        return Plan::Local(Err(
                            "an agent task needs a \"harness\" naming one of the loops this run offers"
                                .to_string(),
                        ));
                    };
                    tasks.spawn_agent(
                        spec,
                        workdir,
                        depth,
                        parent_workdir,
                        session_id,
                        call_id.clone(),
                        harness,
                    )
                }
            })
        });
        let future: HostFuture<Result<abi::Task, String>> = match plan {
            Plan::Local(outcome) => Box::pin(async move { outcome }),
            Plan::Remote {
                sandbox,
                remote_tasks,
                exec_log,
                workdir,
                task_workdir,
                spec,
                timeout_s,
            } => Box::pin(async move {
                spawn_remote_shell(
                    sandbox,
                    remote_tasks,
                    exec_log,
                    workdir,
                    task_workdir,
                    spec,
                    timeout_s,
                )
                .await
            }),
        };
        Box::pin(async move {
            let result = future.await;
            if let Some(journal) = task_journal.as_ref() {
                match &result {
                    Ok(task) => {
                        journal.append(
                            "task.started",
                            serde_json::json!({
                                "call_id": call_id,
                                "task_id": task.id,
                                "kind": kind_label,
                                "at": task.at,
                            }),
                        );
                    }
                    Err(error) => {
                        journal.append(
                            "task.finished",
                            serde_json::json!({
                                "call_id": call_id,
                                "status": "failed",
                                "detail": error,
                            }),
                        );
                        // No task id exists, but mark the call id as terminal for the briefing.
                        let _ = terminal_seen;
                    }
                }
            }
            result
        })
    }

    fn poll(
        accessor: &Accessor<HostState, Self>,
        id: u32,
    ) -> impl std::future::Future<Output = Result<bindings::limes::agent::work::TaskState, String>> + Send
    {
        enum Plan {
            Local(Result<abi::TaskState, String>),
            Remote(
                std::sync::Arc<dyn crate::sandbox::Sandbox>,
                RemoteTaskMap,
                u32,
            ),
        }
        let plan = accessor.with(|mut access| -> Plan {
            let state = access.data_mut();
            if is_remote_task_id(id) {
                return Plan::Remote(state.sandbox.clone(), state.remote_tasks.clone(), id);
            }
            Plan::Local(match state.tasks.clone() {
                None => Err("this session has no task table".to_string()),
                Some(tasks) => tasks.state(id),
            })
        });
        let task_journal = accessor.with(|mut access| access.data_mut().journal.clone());
        let terminal_seen = accessor.with(|mut access| access.data_mut().journaled_tasks.clone());
        let task_table = accessor.with(|mut access| access.data_mut().tasks.clone());
        let future: HostFuture<Result<abi::TaskState, String>> = match plan {
            Plan::Local(outcome) => Box::pin(async move { outcome }),
            Plan::Remote(sandbox, remote_tasks, id) => {
                Box::pin(async move { remote_poll(sandbox, remote_tasks, id).await })
            }
        };
        Box::pin(async move {
            let result = future.await;
            let timed_out = task_table
                .as_ref()
                .map(|tasks| tasks.timed_out(id))
                .unwrap_or(false);
            if let (Some(journal), Ok(state)) = (task_journal.as_ref(), &result) {
                journal_task_terminal(journal, &terminal_seen, id, state, timed_out);
            }
            result
        })
    }

    fn wait(
        accessor: &Accessor<HostState, Self>,
        id: u32,
        timeout_s: u32,
    ) -> impl std::future::Future<Output = Result<bindings::limes::agent::work::TaskState, String>> + Send
    {
        enum Plan {
            NoTable,
            Local(std::sync::Arc<crate::tasks::Tasks>),
            Remote(std::sync::Arc<dyn crate::sandbox::Sandbox>, RemoteTaskMap),
        }
        let plan = accessor.with(|mut access| -> Plan {
            let state = access.data_mut();
            if is_remote_task_id(id) {
                return Plan::Remote(state.sandbox.clone(), state.remote_tasks.clone());
            }
            match state.tasks.clone() {
                None => Plan::NoTable,
                Some(tasks) => Plan::Local(tasks),
            }
        });
        let task_journal = accessor.with(|mut access| access.data_mut().journal.clone());
        let terminal_seen = accessor.with(|mut access| access.data_mut().journaled_tasks.clone());
        let task_table = accessor.with(|mut access| access.data_mut().tasks.clone());
        let call_id = crate::journal::new_call_id("wait");
        let started = Instant::now();
        let future: HostFuture<Result<abi::TaskState, String>> = match plan {
            Plan::NoTable => {
                Box::pin(async move { Err("this session has no task table".to_string()) })
            }
            Plan::Local(tasks) => Box::pin(async move { tasks.wait(id, timeout_s).await }),
            Plan::Remote(sandbox, remote_tasks) => {
                Box::pin(async move { remote_wait(sandbox, remote_tasks, id, timeout_s).await })
            }
        };
        Box::pin(async move {
            let result = future.await;
            // What the wait observed: which task, how long, how it ended. A timeout leaves the
            // task running, so the state is the answer, not a recommendation. Both handle
            // kinds land here, so a remote provider's wait records the same facts.
            if let Some(journal) = task_journal.as_ref() {
                let state = match &result {
                    Ok(abi::TaskState::Running) => "running",
                    Ok(abi::TaskState::Done(_)) => "done",
                    Ok(abi::TaskState::Cancelled) => "cancelled",
                    Ok(abi::TaskState::Failed(_)) => "failed",
                    Err(_) => "error",
                };
                let mut event = serde_json::json!({
                    "call_id": call_id,
                    "task_id": id,
                    "timeout_s": timeout_s,
                    "waited_ms": started.elapsed().as_millis() as u64,
                    "state": state,
                });
                match &result {
                    Ok(abi::TaskState::Done(done)) => {
                        if let Some(exit_code) = done.exit_code {
                            event["exit_code"] = serde_json::json!(exit_code);
                        }
                    }
                    Ok(abi::TaskState::Failed(detail)) => {
                        event["detail"] =
                            serde_json::json!(detail.chars().take(512).collect::<String>());
                    }
                    Err(error) => {
                        event["detail"] =
                            serde_json::json!(error.chars().take(512).collect::<String>());
                    }
                    _ => {}
                }
                journal.append("task.wait", event);
            }
            let timed_out = task_table
                .as_ref()
                .map(|tasks| tasks.timed_out(id))
                .unwrap_or(false);
            if let (Some(journal), Ok(state)) = (task_journal.as_ref(), &result) {
                journal_task_terminal(journal, &terminal_seen, id, state, timed_out);
            }
            result
        })
    }

    fn cancel(
        accessor: &Accessor<HostState, Self>,
        id: u32,
    ) -> impl std::future::Future<Output = Result<bindings::limes::agent::work::TaskState, String>> + Send
    {
        enum Plan {
            Local(Result<abi::TaskState, String>),
            Remote(
                std::sync::Arc<dyn crate::sandbox::Sandbox>,
                RemoteTaskMap,
                u32,
            ),
        }
        let plan = accessor.with(|mut access| -> Plan {
            let state = access.data_mut();
            if is_remote_task_id(id) {
                return Plan::Remote(state.sandbox.clone(), state.remote_tasks.clone(), id);
            }
            Plan::Local(match state.tasks.clone() {
                None => Err("this session has no task table".to_string()),
                Some(tasks) => tasks.cancel(id),
            })
        });
        let task_journal = accessor.with(|mut access| access.data_mut().journal.clone());
        let terminal_seen = accessor.with(|mut access| access.data_mut().journaled_tasks.clone());
        let task_table = accessor.with(|mut access| access.data_mut().tasks.clone());
        let future: HostFuture<Result<abi::TaskState, String>> = match plan {
            Plan::Local(outcome) => Box::pin(async move { outcome }),
            Plan::Remote(sandbox, remote_tasks, id) => {
                Box::pin(async move { remote_cancel(sandbox, remote_tasks, id).await })
            }
        };
        Box::pin(async move {
            let result = future.await;
            let timed_out = task_table
                .as_ref()
                .map(|tasks| tasks.timed_out(id))
                .unwrap_or(false);
            if let (Some(journal), Ok(state)) = (task_journal.as_ref(), &result) {
                journal_task_terminal(journal, &terminal_seen, id, state, timed_out);
            }
            result
        })
    }

    fn all(
        accessor: &Accessor<HostState, Self>,
    ) -> impl std::future::Future<Output = Vec<bindings::limes::agent::work::Task>> + Send {
        let (tasks, sandbox, remote_tasks, task_journal, terminal_seen) =
            accessor.with(|mut access| {
                let state = access.data_mut();
                (
                    state.tasks.clone(),
                    state.sandbox.clone(),
                    state.remote_tasks.clone(),
                    state.journal.clone(),
                    state.journaled_tasks.clone(),
                )
            });
        let future: HostFuture<Vec<abi::Task>> = Box::pin(async move {
            let mut out = match &tasks {
                None => Vec::new(),
                Some(tasks) => tasks.all(),
            };
            // Merge the provider's handles in after the local ones. Best effort: a backend
            // that cannot answer leaves the local table's answer (or none) instead of failing
            // a listing the guest may be using to decide what to do next.
            if sandbox.label() != "local" {
                out.extend(remote_all(sandbox, remote_tasks).await);
            }
            // Observing a terminal state through `task all` records the same terminal fact as
            // poll/wait/cancel: a model that only lists tasks must not leave the journal
            // without the outcome (and timeout fact). The seen set deduplicates whichever
            // call observes it first.
            if let Some(journal) = task_journal.as_ref() {
                for task in &out {
                    let timed_out = if is_remote_task_id(task.id) {
                        false
                    } else {
                        tasks
                            .as_ref()
                            .map(|tasks| tasks.timed_out(task.id))
                            .unwrap_or(false)
                    };
                    journal_task_terminal(
                        journal,
                        &terminal_seen,
                        task.id,
                        &task.state,
                        timed_out,
                    );
                }
            }
            out
        });
        future
    }

    fn execute(
        accessor: &Accessor<HostState, Self>,
        shell: String,
        timeout_s: u32,
    ) -> impl std::future::Future<Output = Result<ExecResult, String>> + Send {
        // The backend Arc is cloned out before the await: the store cannot be borrowed across a
        // suspension point, and the backend may outlive this host call.
        let call_id = crate::journal::new_call_id("command");
        let (sandbox, workdir, session, exec_log, journal) = accessor.with(|mut access| {
            let state = access.data_mut();
            if let Some(journal) = state.journal.as_ref() {
                journal.append(
                    "command.started",
                    serde_json::json!({
                        "call_id": call_id,
                        "label": shell.chars().take(512).collect::<String>(),
                        "timeout_s": timeout_s,
                        "workdir": state.workdir.display().to_string(),
                    }),
                );
            }
            (
                state.sandbox.clone(),
                state.workdir.clone(),
                state.session.clone(),
                state.exec_log.clone(),
                state.journal.clone(),
            )
        });
        async move {
            let log_dir = session.join("log");
            let _ = fs::create_dir_all(&log_dir);
            progress(&format!("$ {}", command_preview(&shell)));
            let started = std::time::Instant::now();
            // A `limes stop` while this awaits is a `session_cancel` on the backend side; the
            // counter is how the host knows the kill was a person's and not the deadline.
            let stop_base = human_stop_base();
            let backend = sandbox.label();
            let outcome = sandbox
                .execute(shell.clone(), timeout_s)
                .await
                .map_err(|error| error.to_wit_string())?;
            let outcome = apply_human_stop(outcome, backend, stop_base);
            let duration_ms = started.elapsed().as_millis() as u64;
            exec_log.record(&crate::exec_log::Entry {
                kind: "exec",
                shell: shell.clone(),
                workdir: workdir.display().to_string(),
                exit: Some(outcome.exit_code as i32),
                duration_ms,
                truncated: outcome.truncated,
                stopped_early: outcome.stopped_early,
            });
            if let Some(journal) = journal.as_ref() {
                journal.append(
                    "command.finished",
                    serde_json::json!({
                        "call_id": call_id,
                        "status": if outcome.exit_code == 0 { "succeeded" } else { "failed" },
                        "exit_code": outcome.exit_code,
                        "duration_ms": duration_ms,
                        "stopped_early": outcome.stopped_early,
                        "truncated": outcome.truncated,
                        "output_preview": outcome.output.chars().take(2048).collect::<String>(),
                    }),
                );
            }
            // A command can leave a `setsid` escapee behind; it has no owner, so take it.
            let inflight = accessor.with(|mut access| access.data_mut().inflight.clone());
            sweep_with(&inflight).await;
            if let Ok(mut f) = fs::File::create(log_dir.join("last-command.txt")) {
                use std::io::Write;
                let _ = writeln!(f, "$ {shell}\n{}", outcome.output);
            }
            Ok(ExecResult {
                exit_code: outcome.exit_code,
                output: outcome.output,
                stopped_early: outcome.stopped_early,
            })
        }
    }

    /// Run a command and stop it as soon as its output contains a pattern in `stop_on`
    /// (the first in list order present) or it produces no output for `hang_s` seconds.
    fn execute_until(
        accessor: &Accessor<HostState, Self>,
        shell: String,
        timeout_s: u32,
        stop_on: Vec<String>,
        hang_s: Option<u32>,
    ) -> impl std::future::Future<Output = Result<ExecResult, String>> + Send {
        let call_id = crate::journal::new_call_id("command");
        let (sandbox, workdir, session, exec_log, journal) = accessor.with(|mut access| {
            let state = access.data_mut();
            if let Some(journal) = state.journal.as_ref() {
                let patterns: Vec<String> = stop_on
                    .iter()
                    .map(|pattern| pattern.chars().take(256).collect::<String>())
                    .collect();
                let mut started = serde_json::json!({
                    "call_id": call_id,
                    "label": shell.chars().take(512).collect::<String>(),
                    "timeout_s": timeout_s,
                    "workdir": state.workdir.display().to_string(),
                });
                if !patterns.is_empty() {
                    started["stop_on"] = serde_json::json!(patterns);
                }
                if let Some(hang) = hang_s {
                    started["hang_s"] = serde_json::json!(hang);
                }
                journal.append("command.started", started);
            }
            (
                state.sandbox.clone(),
                state.workdir.clone(),
                state.session.clone(),
                state.exec_log.clone(),
                state.journal.clone(),
            )
        });
        async move {
            let mut notes: Vec<String> = Vec::new();
            if !stop_on.is_empty() {
                notes.push(format!("stop when the output contains {stop_on:?}"));
            }
            if let Some(hang) = hang_s {
                notes.push(format!("stop after {hang}s without output"));
            }
            let note = if notes.is_empty() {
                String::new()
            } else {
                format!("   ({})", notes.join("; "))
            };
            progress(&format!("$ {}{note}", command_preview(&shell)));
            let started = std::time::Instant::now();
            let stop_base = human_stop_base();
            let backend = sandbox.label();
            // Local `run_shell_watch` publishes chunks itself; a remote blocking backend has
            // no chunk channel, so the host still marks "a command is running" for
            // `limes watch` with the header and removes it when the command ends.
            let _remote_live = if backend == "local" {
                None
            } else {
                Some(LiveLogGuard::start(live_log_path(&session), &shell))
            };
            let outcome = sandbox
                .execute_until(shell.clone(), timeout_s, stop_on.clone(), hang_s)
                .await
                .map_err(|error| error.to_wit_string())?;
            let outcome = apply_human_stop(outcome, backend, stop_base);
            let duration_ms = started.elapsed().as_millis() as u64;
            exec_log.record(&crate::exec_log::Entry {
                kind: "exec",
                shell: shell.clone(),
                workdir: workdir.display().to_string(),
                exit: Some(outcome.exit_code as i32),
                duration_ms,
                truncated: outcome.truncated,
                stopped_early: outcome.stopped_early,
            });
            if let Some(journal) = journal.as_ref() {
                journal.append(
                    "command.finished",
                    serde_json::json!({
                        "call_id": call_id,
                        "status": if outcome.exit_code == 0 { "succeeded" } else { "failed" },
                        "exit_code": outcome.exit_code,
                        "duration_ms": duration_ms,
                        "stopped_early": outcome.stopped_early,
                        "truncated": outcome.truncated,
                        "output_preview": outcome.output.chars().take(2048).collect::<String>(),
                    }),
                );
            }
            let log_dir = session.join("log");
            let _ = fs::create_dir_all(&log_dir);
            if let Ok(mut f) = fs::File::create(log_dir.join("last-command.txt")) {
                use std::io::Write;
                let _ = writeln!(f, "$ {shell}\n{}", outcome.output);
            }
            let inflight = accessor.with(|mut access| access.data_mut().inflight.clone());
            sweep_with(&inflight).await;
            Ok(ExecResult {
                exit_code: outcome.exit_code,
                output: outcome.output,
                stopped_early: outcome.stopped_early,
            })
        }
    }

    /// Run a command and stream its output to the guest as it arrives.
    ///
    /// The outer `Err` is a failure to start (the same cases as `execute`). Once a stream
    /// exists, chunks and one terminal `finished`/`failed` event come from the pump task;
    /// the guest dropping the stream cancels the command's process group, and the host still
    /// records the exec row, the journal fact and `last-command.txt` for the killed command.
    fn execute_stream(
        accessor: &Accessor<HostState, Self>,
        shell: String,
        timeout_s: u32,
        hang_s: Option<u32>,
    ) -> impl std::future::Future<
        Output = Result<wasmtime::component::StreamReader<abi::ExecEvent>, String>,
    > + Send {
        let call_id = crate::journal::new_call_id("command");
        let (sandbox, workdir, session, exec_log, journal, inflight) =
            accessor.with(|mut access| {
                let state = access.data_mut();
                if let Some(journal) = state.journal.as_ref() {
                    let mut started = serde_json::json!({
                        "call_id": call_id,
                        "label": shell.chars().take(512).collect::<String>(),
                        "timeout_s": timeout_s,
                        "stream": true,
                        "workdir": state.workdir.display().to_string(),
                    });
                    if let Some(hang) = hang_s {
                        started["hang_s"] = serde_json::json!(hang);
                    }
                    journal.append("command.started", started);
                }
                (
                    state.sandbox.clone(),
                    state.workdir.clone(),
                    state.session.clone(),
                    state.exec_log.clone(),
                    state.journal.clone(),
                    state.inflight.clone(),
                )
            });
        async move {
            progress(&format!(
                "$ {}   (streaming{})",
                command_preview(&shell),
                hang_s
                    .map(|hang| format!(", stop after {hang}s without output"))
                    .unwrap_or_default()
            ));
            let started = std::time::Instant::now();
            // A `limes stop` while the command runs is a session cancel on a remote backend;
            // the counter lets the pump relabel an interrupted result as the human's stop.
            let stop_base = human_stop_base();
            let backend = sandbox.label();
            let stream = sandbox
                .execute_stream(shell.clone(), timeout_s, hang_s)
                .await
                .map_err(|error| error.to_wit_string())?;

            // The command is running: arm the live log and the pump that records the outcome
            // and forwards events to the guest's stream.
            let live = LiveLogGuard::start(live_log_path(&session), &shell);
            let (events_tx, events_rx) = tokio::sync::mpsc::unbounded_channel::<abi::ExecEvent>();
            let (cancel_tx, cancel_rx) = tokio::sync::watch::channel(false);
            let pump = StreamPumpContext {
                call_id,
                shell: shell.clone(),
                workdir,
                session,
                exec_log,
                journal,
                backend,
                stop_base,
                started,
                inflight: Some(inflight),
                live: Some(live),
            };
            tokio::spawn(pump_command_stream(stream, events_tx, cancel_rx, pump));
            let producer = ExecStreamProducer {
                rx: events_rx,
                cancel: cancel_tx,
                done: false,
            };
            accessor
                .with(|mut access| wasmtime::component::StreamReader::new(&mut access, producer))
                .map_err(|error| format!("could not start the command stream: {error}"))
        }
    }

    /// Several commands at once: started together, results reassembled in input order.
    fn execute_many(
        accessor: &Accessor<HostState, Self>,
        commands: Vec<bindings::limes::agent::work::Command>,
    ) -> impl std::future::Future<Output = Vec<Result<ExecResult, String>>> + Send {
        let call_ids: Vec<String> = commands
            .iter()
            .map(|_| crate::journal::new_call_id("command"))
            .collect();
        let (sandbox, workdir, session, exec_log, journal) = accessor.with(|mut access| {
            let state = access.data_mut();
            if let Some(journal) = state.journal.as_ref() {
                for (command, call_id) in commands.iter().zip(call_ids.iter()) {
                    journal.append(
                        "command.started",
                        serde_json::json!({
                            "call_id": call_id,
                            "label": command.shell.chars().take(512).collect::<String>(),
                            "timeout_s": command.timeout_s,
                            "workdir": state.workdir.display().to_string(),
                            "batch": true,
                        }),
                    );
                }
            }
            (
                state.sandbox.clone(),
                state.workdir.clone(),
                state.session.clone(),
                state.exec_log.clone(),
                state.journal.clone(),
            )
        });
        async move {
            let n = commands.len();
            for command in &commands {
                progress(&format!(
                    "$ {}   ({n} commands, concurrent)",
                    command_preview(&command.shell)
                ));
            }
            let shells: Vec<String> = commands
                .iter()
                .map(|command| command.shell.clone())
                .collect();
            let batch: Vec<crate::sandbox::Command> = commands
                .into_iter()
                .map(|command| crate::sandbox::Command::new(command.shell, command.timeout_s))
                .collect();
            let started = std::time::Instant::now();
            let stop_base = human_stop_base();
            let backend = sandbox.label();
            let mut results = sandbox
                .execute_many(batch)
                .await
                .into_iter()
                .map(|slot| slot.map(|result| apply_human_stop(result, backend, stop_base)));
            let elapsed_ms = started.elapsed().as_millis() as u64;
            let mut slots: Vec<Result<ExecResult, String>> = Vec::with_capacity(n);
            let mut log = String::new();
            for (index, shell) in shells.iter().enumerate() {
                let call_id = &call_ids[index];
                match results.next() {
                    Some(Ok(result)) => {
                        exec_log.record(&crate::exec_log::Entry {
                            kind: "batch",
                            shell: shell.clone(),
                            workdir: workdir.display().to_string(),
                            exit: Some(result.exit_code as i32),
                            // One request covers the whole batch, so each line carries the
                            // batch's wall time rather than a per-command slice.
                            duration_ms: elapsed_ms,
                            truncated: result.truncated,
                            stopped_early: result.stopped_early,
                        });
                        if let Some(journal) = journal.as_ref() {
                            journal.append(
                                "command.finished",
                                serde_json::json!({
                                    "call_id": call_id,
                                    "status": if result.exit_code == 0 { "succeeded" } else { "failed" },
                                    "exit_code": result.exit_code,
                                    "duration_ms": elapsed_ms,
                                    "stopped_early": result.stopped_early,
                                    "truncated": result.truncated,
                                    "output_preview": result.output.chars().take(2048).collect::<String>(),
                                    "batch": true,
                                }),
                            );
                        }
                        log.push_str(&format!("$ {shell}\n{}\n", result.output));
                        slots.push(Ok(ExecResult {
                            exit_code: result.exit_code,
                            output: result.output,
                            stopped_early: result.stopped_early,
                        }));
                    }
                    Some(Err(error)) => {
                        let message = error.to_wit_string();
                        if let Some(journal) = journal.as_ref() {
                            journal.append(
                                "command.finished",
                                serde_json::json!({
                                    "call_id": call_id,
                                    "status": "failed",
                                    "error": message,
                                    "duration_ms": elapsed_ms,
                                    "batch": true,
                                }),
                            );
                        }
                        log.push_str(&format!("[harness] a command failed: {message}\n"));
                        slots.push(Err(message));
                    }
                    None => {
                        log.push_str("[harness] a command task failed\n");
                        if let Some(journal) = journal.as_ref() {
                            journal.append(
                                "command.finished",
                                serde_json::json!({
                                    "call_id": call_id,
                                    "status": "unknown",
                                    "duration_ms": elapsed_ms,
                                    "batch": true,
                                }),
                            );
                        }
                        slots.push(Err("the command task failed".to_string()));
                    }
                }
            }
            let log_dir = session.join("log");
            let _ = fs::create_dir_all(&log_dir);
            let inflight = accessor.with(|mut access| access.data_mut().inflight.clone());
            sweep_with(&inflight).await;
            if let Ok(mut f) = fs::File::create(log_dir.join("last-batch.txt")) {
                use std::io::Write;
                let _ = f.write_all(log.as_bytes());
            }
            slots
        }
    }
}

impl bindings::limes::agent::llm::HostWithStore<HostState> for HasSelf<HostState> {
    fn complete(
        accessor: &Accessor<HostState, Self>,
        messages: String,
    ) -> impl std::future::Future<Output = Result<String, String>> + Send {
        // Take what this call needs, and advance the mock script before awaiting.
        let call_id = crate::journal::new_call_id("llm");
        let (mock_line, mock_usage, budget, journal) = accessor.with(|mut access| {
            let state = access.data_mut();
            if let Some(journal) = state.journal.as_ref() {
                journal.append(
                    "llm.started",
                    serde_json::json!({
                        "call_id": call_id,
                        "messages_sha256": crate::exec_log::sha256_hex(&messages),
                        "messages_chars": messages.chars().count(),
                    }),
                );
            }
            let task = state.task.clone();
            let line = match &mut state.mock {
                Some(script) => script.next_for(&task),
                None => None,
            };
            (
                line,
                state.mock_usage,
                state.budget.clone(),
                state.journal.clone(),
            )
        });
        async move {
            // The host enforces the ceiling, and it is the tree's ceiling: a sub-agent that
            // spends here spends the same budget its parent is counting against.
            if budget.exhausted() {
                return Err(format!(
                    "stopped: spend {} reached the budget {}",
                    budget.spent_micros(),
                    budget.limit_micros()
                ));
            }
            if let Some(line) = mock_line {
                let reply = mock_reply(&line);
                accessor.with(|mut access| {
                    let state = access.data_mut();
                    state.turns += 1;
                    let before = state.usage.cost_micros;
                    match mock_usage {
                        Some((i, o, c)) => {
                            // The scripted usage is what this call "reported", so the context
                            // reading follows the same path a real provider would.
                            state.last_input_tokens = i;
                            charge(&mut state.usage, i, o, c)
                        }
                        // No scripted usage: estimate, so a ceiling still means something.
                        None => charge(
                            &mut state.usage,
                            messages.len() as u64 / 4,
                            reply.len() as u64 / 4,
                            0,
                        ),
                    }
                    state.budget.charge(state.usage.cost_micros - before);
                    if let Some(journal) = journal.as_ref() {
                        journal.append(
                            "llm.finished",
                            serde_json::json!({
                                "call_id": call_id,
                                "status": "succeeded",
                                "text_sha256": crate::exec_log::sha256_hex(&reply),
                                "text_preview": reply.chars().take(1024).collect::<String>(),
                                "input_tokens": state.usage.input_tokens,
                                "output_tokens": state.usage.output_tokens,
                                "cost_micros": state.usage.cost_micros,
                            }),
                        );
                    }
                    persist_meta(state, "running", None);
                    progress(&format!(
                        "turn {} · ctx {}/{} · {} in / {} out · ${:.4}",
                        state.turns,
                        fmt_tokens(state.last_input_tokens),
                        fmt_tokens(state.settings.context_limit as u64),
                        fmt_tokens(state.usage.input_tokens),
                        fmt_tokens(state.usage.output_tokens),
                        state.usage.cost_micros as f64 / 1_000_000.0
                    ));
                });
                return Ok(reply);
            }
            // The client owns provider shapes, retries and error classification; this
            // call is blocking, so it runs off the async worker.
            let client = match crate::llm::Client::from_env() {
                Ok(client) => client,
                Err(e) => return Err(format!("bad-request: {e}")),
            };
            let messages_for_client = messages.clone();
            let completion =
                match tokio::task::spawn_blocking(move || client.complete(&messages_for_client))
                    .await
                {
                    Ok(result) => result,
                    Err(e) => return Err(format!("network: the request task failed: {e}")),
                };
            let completion = match completion {
                Ok(completion) => completion,
                Err(err) => return Err(err.render()),
            };
            accessor.with(|mut access| {
                let state = access.data_mut();
                state.turns += 1;
                let usage = &completion.usage;
                if usage.input > 0 {
                    state.last_input_tokens = usage.input;
                }
                let before = state.usage.cost_micros;
                if usage.input == 0 && usage.output == 0 {
                    // Nothing reported: estimate so the ceiling stays meaningful.
                    charge(
                        &mut state.usage,
                        messages.len() as u64 / 4,
                        completion.text.len() as u64 / 4,
                        0,
                    );
                } else {
                    charge_reported(&mut state.usage, usage);
                }
                // The billed cost, added to the tree's counter, not just this agent's.
                state.budget.charge(state.usage.cost_micros - before);
                if let Some(journal) = journal.as_ref() {
                    journal.append(
                        "llm.finished",
                        serde_json::json!({
                            "call_id": call_id,
                            "status": if matches!(completion.finish, crate::llm::Finish::Finished) { "succeeded" } else { "failed" },
                            "text_sha256": crate::exec_log::sha256_hex(&completion.text),
                            "text_preview": completion.text.chars().take(1024).collect::<String>(),
                            "input_tokens": state.usage.input_tokens,
                            "output_tokens": state.usage.output_tokens,
                            "cost_micros": state.usage.cost_micros,
                        }),
                    );
                }
                persist_meta(state, "running", None);
                progress(&format!(
                    "turn {} · ctx {}/{} · {} in / {} out · ${:.4}",
                    state.turns,
                    fmt_tokens(state.last_input_tokens),
                    fmt_tokens(state.settings.context_limit as u64),
                    fmt_tokens(state.usage.input_tokens),
                    fmt_tokens(state.usage.output_tokens),
                    state.usage.cost_micros as f64 / 1_000_000.0
                ));
            });
            match completion.finish {
                crate::llm::Finish::Finished => Ok(completion.text),
                crate::llm::Finish::Truncated => Err(format!(
                    "truncated: the reply hit the output limit after {} tokens; answer with a shorter reply",
                    completion.usage.output
                )),
                crate::llm::Finish::Refused(reason) => Err(format!("refused: {reason}")),
                crate::llm::Finish::ToolCall => Err(
                    "tool-call: this runtime does not use tool calling; reply with exactly one JSON object"
                        .to_string(),
                ),
            }
        }
    }
}

// ---- run ------------------------------------------------------------------------------

fn mock_reply(line: &str) -> String {
    // A mock reply is the model's raw text: JSON escapes inside it stay JSON escapes.
    line.trim_end_matches('\\').to_string()
}

/// A scripted model with one cursor per task.
///
/// `@key=<task>` lines belong to that exact task; the rest belong to every other task. The
/// HTTP mock speaks the same syntax, so a test reads the same either way. Without the split a
/// parent and its sub-agent would consume one script and get each other's replies.
struct MockScript {
    scripts: HashMap<String, Vec<String>>,
    cursors: HashMap<String, usize>,
}

impl MockScript {
    fn load(text: &str) -> Self {
        let mut scripts: HashMap<String, Vec<String>> = HashMap::new();
        for line in text.lines().filter(|l| !l.is_empty()) {
            let mut key = "default".to_string();
            let mut body = line;
            if let Some(rest) = line.strip_prefix("@key=") {
                match rest.find(" {") {
                    Some(cut) => {
                        key = rest[..cut].trim().to_string();
                        body = &rest[cut + 1..];
                    }
                    None => {
                        key = rest.trim().to_string();
                        body = "{}";
                    }
                }
            }
            scripts.entry(key).or_default().push(body.to_string());
        }
        Self {
            scripts,
            cursors: HashMap::new(),
        }
    }

    fn next_for(&mut self, task: &str) -> Option<String> {
        let key = if self.scripts.contains_key(task.trim()) {
            task.trim().to_string()
        } else {
            "default".to_string()
        };
        let script = self.scripts.get(&key)?;
        let cursor = self.cursors.entry(key).or_insert(0);
        let line = script.get(*cursor)?.clone();
        *cursor += 1;
        Some(line)
    }
}

fn load_mock() -> Option<MockScript> {
    let path = std::env::var_os("LIMES_MOCK")?;
    let text = fs::read_to_string(path).ok()?;
    Some(MockScript::load(&text))
}

/// The settings one agent runs under. A sub-agent inherits the run's choices, not the
/// parent's spend: the ceiling is shared through `TreeBudget`, everything else is per agent.
fn settings_for(allow_subagents: bool, harnesses: &[AgentHarness]) -> SettingsSnapshot {
    SettingsSnapshot {
        max_turns: std::env::var("LIMES_MAX_TURNS")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(40),
        // Prefer the model's own window, so a 32k model is not budgeted as 128k.
        context_limit: crate::llm::resolve_context_limit() as u32,
        subagents: allow_subagents,
        max_cost_micros: std::env::var("LIMES_MAX_COST")
            .ok()
            .and_then(|v| v.parse::<f64>().ok())
            .map(|usd| (usd * 1_000_000.0).round() as u64)
            .unwrap_or(0),
        harnesses: harnesses
            .iter()
            .map(|h| bindings::limes::agent::state::Harness {
                name: h.name.clone(),
                hint: h.hint.clone(),
            })
            .collect(),
    }
}

/// Which backend `LIMES_SANDBOX` asks for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SandboxMode {
    /// Commands run in this process, exactly as before the seam existed.
    Local,
    /// Commands run in an OpenSandbox sandbox (lifecycle + execd provider).
    OpenSandbox,
    /// Environment-driven: OpenSandbox when an endpoint is configured, else Local.
    Auto,
}

/// Parse `LIMES_SANDBOX`; unset or empty means `local`, the fallback every deployment keeps.
///
/// An unknown value is an error, never a silent fallback: a run that believes it is isolated
/// while it is not is worse than a run that refuses to start.
fn sandbox_mode() -> Result<SandboxMode> {
    match std::env::var("LIMES_SANDBOX").unwrap_or_default().trim() {
        "" | "local" => Ok(SandboxMode::Local),
        "opensandbox" => Ok(SandboxMode::OpenSandbox),
        "auto" => Ok(SandboxMode::Auto),
        "uds" => Err(anyhow!(
            "LIMES_SANDBOX=uds was removed: the in-repo sandboxd/UDS backend is gone; use \"local\", \"auto\" or \"opensandbox\""
        )),
        "tcp" => Err(anyhow!(
            "LIMES_SANDBOX=tcp is not a backend; use \"local\", \"auto\" or \"opensandbox\""
        )),
        other => Err(anyhow!(
            "unknown LIMES_SANDBOX={other:?}; use \"local\", \"auto\" or \"opensandbox\""
        )),
    }
}

/// Resolve `auto` once, so every consumer (factory, startup gate, doctor) agrees.
fn resolved_mode() -> Result<SandboxMode> {
    match sandbox_mode()? {
        SandboxMode::Auto => {
            let endpoint = std::env::var("OPENSANDBOX_ENDPOINT").unwrap_or_default();
            if endpoint.trim().is_empty() {
                Ok(SandboxMode::Local)
            } else {
                Ok(SandboxMode::OpenSandbox)
            }
        }
        mode => Ok(mode),
    }
}

/// Build the backend `LIMES_SANDBOX` asks for.
///
/// The local backend gets the live process-group registry, so a `limes stop` aimed at this
/// process still finds the commands it started. A provider client is configured from its own
/// environment (`OPENSANDBOX_*`, see `sandbox_opensandbox.rs`); the session workdir is the
/// provider's business, and the two containers must mount the same absolute path
/// (`sandbox.rs` mismatch 3).
fn sandbox_for(
    workdir: &Path,
    session: &Path,
    inflight: &Inflight,
) -> Result<std::sync::Arc<dyn crate::sandbox::Sandbox>> {
    Ok(match resolved_mode()? {
        SandboxMode::Auto => unreachable!("resolved_mode never returns Auto"),
        SandboxMode::Local => std::sync::Arc::new(crate::sandbox::LocalSandbox::with_inflight(
            workdir,
            session,
            inflight.clone(),
        )),
        SandboxMode::OpenSandbox => {
            std::sync::Arc::new(crate::sandbox_opensandbox::OpenSandboxSandbox::from_env())
        }
    })
}

/// One `limes doctor` line: which backend this environment asks for, and whether it answers.
///
/// Never fails and never hangs the diagnostic: an unreachable backend is printed, not raised,
/// because `doctor` still has the rest of the truth to tell. The probe has its own cap on top
/// of the client's five-second handshake watchdog.
pub async fn sandbox_doctor_line() -> String {
    let workdir = PathBuf::from(std::env::var("LIMES_WORKDIR").unwrap_or_else(|_| ".".to_string()));
    let sandbox = match sandbox_for(&workdir, Path::new(""), &Inflight::default()) {
        Ok(sandbox) => sandbox,
        Err(error) => return format!("invalid: {error:#}"),
    };
    match tokio::time::timeout(std::time::Duration::from_secs(5), sandbox.ping()).await {
        Ok(Ok(info)) => {
            let session = info
                .session
                .as_deref()
                .map(|session| format!(" session={session}"))
                .unwrap_or_default();
            format!(
                "{} (reachable: v{} transport={}{session}, uptime {} ms)",
                sandbox.describe(),
                info.version,
                info.transport,
                info.uptime_ms
            )
        }
        Ok(Err(error)) => format!(
            "{} (unreachable: {})",
            sandbox.describe(),
            error.to_wit_string()
        ),
        Err(_) => format!("{} (unreachable: no answer within 5 s)", sandbox.describe()),
    }
}

#[allow(clippy::too_many_arguments)]
fn state_for(
    session: PathBuf,
    session_id: String,
    task: String,
    settings: SettingsSnapshot,
    budget: std::sync::Arc<crate::budget::TreeBudget>,
    carried: crate::sessions::Meta,
) -> Result<HostState> {
    let inbox = session_inbox(&session);
    let exec_log = std::sync::Arc::new(crate::exec_log::ExecLog::for_session(&session));
    let journal = if session.as_os_str().is_empty() {
        None
    } else {
        Some(std::sync::Arc::new(crate::journal::Journal::for_session(
            &session,
        )))
    };
    let workdir = PathBuf::from(std::env::var("LIMES_WORKDIR").unwrap_or_else(|_| ".".to_string()));
    let inflight = Inflight::default();
    // An explicit `LIMES_LOCAL_SANDBOX=bwrap` that cannot run must stop the run before a
    // single command is executed unconfined. `auto` never errors: it falls back to the
    // legacy wrapper and `limes doctor` says why. The check lives in the startup path, not
    // in the backend factory, so a diagnostic asking what would run does not fail.
    if matches!(resolved_mode()?, SandboxMode::Local) {
        crate::bwrap::resolution().map_err(|error| anyhow!("{error}"))?;
    }
    let sandbox = sandbox_for(&workdir, &session, &inflight)?;
    Ok(HostState {
        session,
        session_id,
        task,
        turns: 0,
        workdir,
        mock: load_mock(),
        mock_usage: std::env::var("LIMES_MOCK_USAGE").ok().and_then(|v| {
            let parts: Vec<u64> = v.split(',').filter_map(|p| p.trim().parse().ok()).collect();
            if parts.len() == 3 {
                Some((parts[0], parts[1], parts[2]))
            } else {
                None
            }
        }),
        settings,
        budget,
        usage: UsageSnapshot {
            input_tokens: 0,
            output_tokens: 0,
            cached_tokens: 0,
            cost_micros: 0,
            elapsed_ms: 0,
            last_input_tokens: 0,
        },
        last_input_tokens: 0,
        tasks: None,
        inbox,
        inbox_offset: 0,
        exec_log,
        journal,
        journaled_tasks: std::sync::Arc::new(std::sync::Mutex::new(BTreeSet::new())),
        inflight,
        sandbox,
        remote_tasks: std::sync::Arc::new(std::sync::Mutex::new(HashMap::new())),
        depth: 0,
        started: Instant::now(),
        carried,
    })
}

fn engine() -> Result<Engine> {
    let mut config = Config::new();
    config.wasm_component_model_async(true);
    Engine::new(&config).map_err(|e| anyhow!("{e}"))
}

/// One compiled component + linker, reused by every session in this process.
/// Run one sub-agent to completion. Called on the job's worker thread — never from inside another
/// store's event loop, which wasmtime forbids.
#[allow(clippy::too_many_arguments)]
pub async fn run_subagent(
    parts: std::sync::Arc<crate::tasks::Parts>,
    tasks: std::sync::Arc<crate::tasks::Tasks>,
    task: String,
    session: String,
    id: u32,
    inflight: Inflight,
    depth: u32,
    workdir: Option<PathBuf>,
    harness: String,
    parent: String,
    parent_call_id: String,
) -> Result<String, String> {
    let component = parts
        .components
        .get(&harness)
        .cloned()
        .ok_or_else(|| format!("unknown harness \"{harness}\"; this run does not load it"))?;
    let dir = PathBuf::from(&session);
    fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    // Each sub-agent has its own session directory. A legacy transcript there is adopted the
    // same way (normally a no-op for a fresh child), so guest and reader agree on one path.
    prepare_transcript(&dir).map_err(|e| e.to_string())?;
    // Read the record next to the transcript, not by id: with a relative `LIMES_HOME` the
    // session path is relative and an id lookup would miss the record `spawn_agent` wrote.
    let carried =
        crate::tasks::meta_at(&dir).unwrap_or_else(|| crate::sessions::Meta::new(&session, &task));
    let sha256 = parts
        .harnesses
        .iter()
        .find(|h| h.name == harness)
        .map(|h| h.sha256.clone())
        .unwrap_or_default();
    let mut carried = carried;
    carried.harness = Some(harness.clone());
    carried.component_sha256 = Some(sha256);
    let mut state = state_for(
        dir,
        session.clone(),
        task.clone(),
        settings_for(parts.allow_subagents, &parts.harnesses),
        parts.budget.clone(),
        carried,
    )
    .map_err(|error| error.to_string())?;
    // The caller resolved the path already (relative paths are relative to the parent's
    // directory, so "work/a" means the same thing to whichever agent reads it).
    if let Some(dir) = workdir {
        state.workdir = dir;
    }
    state.depth = depth;
    if let Some(journal) = state.journal.as_ref() {
        journal.append(
            "session.started",
            serde_json::json!({
                "task": task.chars().take(4096).collect::<String>(),
                "harness": harness,
                "subagent": true,
                "parent": parent,
                "parent_call_id": parent_call_id,
            }),
        );
    }
    // The child's own tasks table, so its commands and its own sub-agents are accounted for.
    state.tasks = Some(crate::tasks::Tasks::new(
        parts.clone(),
        state.session.clone(),
    ));
    // The tree shares one registry, so the parent's reaper recognises this child's commands.
    state.inflight = inflight;
    // The backend was built from what `state_for` knew; a sub-agent overrides its workdir and
    // joins the tree's process-group registry afterwards, so rebuild it from the final values.
    state.sandbox = sandbox_for(&state.workdir, &state.session, &state.inflight)
        .map_err(|error| error.to_string())?;
    let mut store = Store::new(&parts.engine, state);
    // A cancel can arrive before this runner takes its first step. Writing "running" then
    // would overwrite the cancellation that was just recorded and leave the child's own
    // meta.json claiming work that is over.
    if tasks.was_killed(id) {
        persist_meta(store.data(), "cancelled", None);
        return Err("cancelled before the sub-agent started".to_string());
    }
    persist_meta(store.data(), "running", None);

    let instance = bindings::LimesAgent::instantiate_async(&mut store, &component, &parts.linker)
        .await
        .map_err(|e| format!("instantiating sub-agent {id} on the \"{harness}\" harness: {e}"))?;
    let result = store
        .run_concurrent(async |accessor| {
            instance
                .limes_agent_agent()
                .call_run(accessor, task.clone())
                .await
        })
        .await
        .map_err(|e| format!("driving sub-agent {id}: {e}"))?
        .map_err(|e| format!("sub-agent {id} failed: {e}"))?;
    if let Some(t) = store.data().tasks.clone() {
        t.stop_all();
    }
    store.data().inflight.kill_own();
    match &result {
        Ok(summary) => persist_meta(store.data(), "done", Some(summary)),
        Err(reason) => persist_meta(store.data(), "failed", Some(reason)),
    }
    result
}

/// `sha256` of the component file, as the doctor prints it and as an operator can pin it.
pub fn component_sha256(path: &Path) -> Result<String, std::io::Error> {
    use sha2::{Digest, Sha256};
    let bytes = fs::read(path)?;
    let mut h = Sha256::new();
    h.update(&bytes);
    Ok(format!("{:x}", h.finalize()))
}

/// Refuse to run a brain that is not the one the operator pinned.
///
/// The component is the part of this system that decides everything, so "which bytes am I
/// running" deserves an answer before the first token is spent. Unset means "accept what is
/// there" (the local loop and the tests need that); set means the file must match.
fn verify_component(path: &Path) -> Result<()> {
    let expected = match std::env::var("LIMES_AGENT_SHA256") {
        Ok(value) if !value.trim().is_empty() => value.trim().to_ascii_lowercase(),
        _ => return Ok(()),
    };
    let actual = component_sha256(path)
        .map_err(|e| anyhow!("reading the agent component at {}: {e}", path.display()))?;
    if actual != expected {
        anyhow::bail!(
            "the agent component does not match LIMES_AGENT_SHA256\n  expected {expected}\n  actual   {actual}\n  file     {}\nRefusing to run a brain that is not the pinned one.",
            path.display()
        );
    }
    Ok(())
}

pub struct Runtime {
    engine: Engine,
    /// The run's own loop, kept for the pin and for `version`/`prompt`.
    component: Component,
    /// Every loop the model may name, by that name. Always contains the run's own.
    components: std::sync::Arc<std::collections::HashMap<String, Component>>,
    /// The digest of the run's own component.
    component_sha256: String,
    /// The name the run's own component is offered under (`minimal` unless renamed).
    default_harness: String,
    /// The same set in the order the operator listed it, with the hint the model reads.
    harnesses: Vec<AgentHarness>,
    linker: Linker<HostState>,
    /// Whether this process may start sub-agents. Per run, never from the environment.
    allow_subagents: bool,
}

/// The name of the loop the run starts with, and the only one that always exists. An
/// operator may rename it with `LIMES_HARNESS_NAME` when the component they start with is not
/// the minimal harness (the experiment runner does this for the `plan` arm).
pub const DEFAULT_HARNESS: &str = "minimal";

fn default_harness_name() -> Result<String> {
    let name = std::env::var("LIMES_HARNESS_NAME").unwrap_or_else(|_| DEFAULT_HARNESS.to_string());
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(anyhow!("LIMES_HARNESS_NAME is empty"));
    }
    if name.contains(',') || name.contains('=') {
        return Err(anyhow!(
            "LIMES_HARNESS_NAME must not contain ',' or '=' (got {name:?})"
        ));
    }
    Ok(name)
}

/// What a harness is called and what the model is told about it.
#[derive(Debug, Clone)]
pub struct AgentHarness {
    pub name: String,
    pub hint: String,
    /// The digest of the component bytes this name loads. Recorded in every session it runs
    /// and printed by `doctor`, so "which loop ran this" has an answer with a hash in it.
    pub sha256: String,
}

/// One line the model reads before choosing a loop. It describes the loop, not a workflow
/// the model must follow; a harness with no table entry still loads, with a generic hint.
fn harness_hint(name: &str) -> &'static str {
    match name {
        "minimal" => "one action per turn; nothing is decided for you beyond the protocol",
        "plan" => "plans a short sequence first, then executes and checks it step by step",
        "code" => "acts by writing and running code, then inspects the result",
        "code-moonbit" => "acts by editing MoonBit and running the project's check/test/build loop",
        "verify" => "drafts, verifies with real commands, and revises before claiming done",
        "research" => "scopes the question, gathers evidence, and cites what it used",
        _ => "a model loop this run provides; its hint is not known to the runtime",
    }
}

/// Parse `LIMES_HARNESSES` and load every named component.
///
/// Format: `name=path` entries separated by commas; a bare path keeps the default name.
/// The run's own component is always `minimal` and needs no entry. A malformed list is a
/// startup error: a run that silently had one loop fewer would be a lie about what it is.
fn load_harnesses(
    engine: &Engine,
    default_path: &Path,
    default_name: &str,
) -> Result<(
    std::collections::HashMap<String, Component>,
    Vec<AgentHarness>,
)> {
    let mut specs: Vec<(String, std::path::PathBuf)> =
        vec![(default_name.to_string(), default_path.to_path_buf())];
    if let Some(raw) = std::env::var_os("LIMES_HARNESSES") {
        for entry in raw
            .to_string_lossy()
            .split(',')
            .map(str::trim)
            .filter(|e| !e.is_empty())
        {
            let (name, path) = match entry.split_once('=') {
                Some((name, path)) => (
                    name.trim().to_string(),
                    std::path::PathBuf::from(path.trim()),
                ),
                None => (default_name.to_string(), std::path::PathBuf::from(entry)),
            };
            if name.is_empty() {
                return Err(anyhow!(
                    "LIMES_HARNESSES has an entry with no name: {entry}"
                ));
            }
            if path.as_os_str().is_empty() {
                return Err(anyhow!("LIMES_HARNESSES names {name} with no path"));
            }
            if specs.iter().any(|(known, _)| *known == name) {
                return Err(anyhow!("LIMES_HARNESSES names {name} twice"));
            }
            specs.push((name, path));
        }
    }
    let mut components = std::collections::HashMap::new();
    let mut listed = Vec::new();
    for (name, path) in specs {
        let component = Component::from_file(engine, &path)
            .map_err(|e| anyhow!("loading the \"{name}\" harness at {}: {e}", path.display()))?;
        let sha256 = component_sha256(&path)
            .map_err(|e| anyhow!("hashing the \"{name}\" harness at {}: {e}", path.display()))?;
        listed.push(AgentHarness {
            name: name.clone(),
            hint: harness_hint(&name).to_string(),
            sha256,
        });
        components.insert(name, component);
    }
    Ok((components, listed))
}

impl Runtime {
    pub fn new(component_path: &Path, allow_subagents: bool) -> Result<Self> {
        // Own the whole descendant tree: orphans come to us, and a sweep can find strays.
        crate::reaper::become_subreaper();
        verify_component(component_path)?;
        let engine = engine()?;
        let component = Component::from_file(&engine, component_path).map_err(|e| {
            anyhow!(
                "loading the agent component at {}: {e}",
                component_path.display()
            )
        })?;
        let default_harness = default_harness_name()?;
        let component_sha256 = component_sha256(component_path)
            .map_err(|e| anyhow!("hashing the agent component: {e}"))?;
        let (components, harnesses) = load_harnesses(&engine, component_path, &default_harness)?;
        let mut linker: Linker<HostState> = Linker::new(&engine);
        bindings::LimesAgent::add_to_linker::<_, HasSelf<HostState>>(
            &mut linker,
            |s: &mut HostState| s,
        )?;
        Ok(Self {
            engine,
            component,
            components: std::sync::Arc::new(components),
            component_sha256,
            default_harness,
            harnesses,
            linker,
            allow_subagents,
        })
    }

    /// The name the run's own component is offered under.
    pub fn default_harness(&self) -> &str {
        &self.default_harness
    }

    /// The harness names this run offers, in the order the operator listed them.
    pub fn harness_names(&self) -> Vec<String> {
        self.harnesses.iter().map(|h| h.name.clone()).collect()
    }

    /// The model-facing prompt, from the component (no second artifact needed).
    pub async fn prompt(&self) -> Result<String> {
        let mut store = Store::new(
            &self.engine,
            state_for(
                PathBuf::new(),
                "prompt".into(),
                "prompt".into(),
                settings_for(self.allow_subagents, &self.harnesses),
                crate::budget::TreeBudget::unlimited(),
                crate::sessions::Meta::new("prompt", "prompt"),
            )?,
        );
        let instance =
            bindings::LimesAgent::instantiate_async(&mut store, &self.component, &self.linker)
                .await?;
        let out = store
            .run_concurrent(async |accessor| {
                instance.limes_agent_agent().call_prompt(accessor).await
            })
            .await??;
        Ok(out)
    }

    /// The component's own version line.
    pub async fn version(&self) -> Result<String> {
        let mut store = Store::new(
            &self.engine,
            state_for(
                PathBuf::new(),
                "version".into(),
                "version".into(),
                settings_for(self.allow_subagents, &self.harnesses),
                crate::budget::TreeBudget::unlimited(),
                crate::sessions::Meta::new("version", "version"),
            )?,
        );
        let instance =
            bindings::LimesAgent::instantiate_async(&mut store, &self.component, &self.linker)
                .await?;
        let out = store
            .run_concurrent(async |accessor| {
                instance.limes_agent_agent().call_version(accessor).await
            })
            .await??;
        Ok(out)
    }

    /// Run one session to completion. Each session gets its own Store and instance.
    pub async fn run(&self, task: String, session_id: String) -> Result<String> {
        let dir = crate::sessions::session_dir(&session_id);
        fs::create_dir_all(&dir)?;
        let _lock = crate::sessions::SessionLock::acquire(&session_id)?;
        // The transcript lives in `<session>/memory/`; adopt a session written before that and
        // leave the old name as a symlink. Under the lock, so two runs cannot race the move.
        prepare_transcript(&dir)?;
        let journal = crate::journal::Journal::for_session(&dir);
        let prior_events = crate::journal::read(&dir);
        let resumed = !prior_events.is_empty();
        let resume_count = prior_events
            .iter()
            .filter(|event| {
                event.get("kind").and_then(|kind| kind.as_str()) == Some("session.resumed")
            })
            .count() as u64
            + 1;
        let mut start_data = serde_json::json!({
            "task": task.chars().take(4096).collect::<String>(),
            "harness": self.default_harness,
            "component_sha256": self.component_sha256,
        });
        if resumed {
            start_data["resume_count"] = serde_json::json!(resume_count);
        }
        journal.append(
            if resumed {
                "session.resumed"
            } else {
                "session.started"
            },
            start_data,
        );

        // The human's brake is a signal to this process, never a file a command could write.
        // Install the handler *before* publishing the pid: a run that advertised a pid while
        // SIGUSR1 still had its default action would be killed by `limes stop`, not stopped.
        // No handler (an exotic platform) means no advertised brake: `limes stop` then says
        // there is no running host instead of pointing at a pid that cannot be reached.
        let _host_pid = if install_human_stop_listener() {
            Some(HostPidGuard::publish(&dir)?)
        } else {
            None
        };

        // A resumed session keeps its start time and adds to its own counters.
        let mut carried = crate::sessions::Meta::load(&session_id)
            .unwrap_or_else(|| crate::sessions::Meta::new(&session_id, &task));
        carried.task = task.clone();
        carried.finished = None;
        // Which loop approached this session, and which bytes that was: the record answers
        // both, and a resume records the loop it was resumed with.
        carried.harness = Some(self.default_harness.clone());
        carried.component_sha256 = Some(self.component_sha256.clone());
        let settings = settings_for(self.allow_subagents, &self.harnesses);
        // What earlier runs of this session already spent counts against the same ceiling:
        // a restart must not refresh a budget.
        let budget = crate::budget::TreeBudget::resumed(
            settings.max_cost_micros,
            (carried.cost_usd * 1_000_000.0).round() as u64,
        );
        let mut store = Store::new(
            &self.engine,
            state_for(
                dir.clone(),
                session_id.clone(),
                task.clone(),
                settings,
                budget.clone(),
                carried,
            )?,
        );
        // A resumed session continues from the inbox position recorded in its last verified
        // checkpoint. A stale or absent checkpoint starts at byte 0: at-least-once delivery
        // would rather repeat a message than lose one.
        if resumed {
            store.data_mut().inbox_offset = crate::journal::resume_inbox_offset(&dir);
        }
        // A person's SIGUSR1 must reach a remote provider, not just this process's
        // `Inflight`: only a session-wide watcher can cancel remote groups (A5). It is
        // installed before the guest runs and dropped when `run` returns on any path.
        let _remote_stop_watch = RemoteStopWatch::start(store.data().sandbox.clone());
        // One task table per session; each agent job gets its own worker thread (M0).
        let tree_inflight = store.data().inflight.clone();
        store.data_mut().tasks = Some(crate::tasks::Tasks::new(
            std::sync::Arc::new(crate::tasks::Parts {
                engine: self.engine.clone(),
                components: self.components.clone(),
                harnesses: self.harnesses.clone(),
                linker: self.linker.clone(),
                inflight: tree_inflight,
                allow_subagents: self.allow_subagents,
                budget: budget.clone(),
            }),
            dir.clone(),
        ));
        // A remote backend runs commands in a separate process: fail before the first turn
        // (and before the session is announced as running) when it cannot be reached. The
        // message is the WIT-facing "sandbox unavailable: ..." text, so an operator sees the
        // endpoint and the error rather than a mysterious first-command failure.
        if let Err(error) = store.data().sandbox.ping().await {
            let reason = error.to_wit_string();
            persist_meta(store.data(), "failed", Some(&reason));
            return Err(anyhow!("{reason}"));
        }
        persist_meta(store.data(), "running", None);
        let instance =
            bindings::LimesAgent::instantiate_async(&mut store, &self.component, &self.linker)
                .await?;
        let work = store.run_concurrent(async |accessor| {
            instance
                .limes_agent_agent()
                .call_run(accessor, task.clone())
                .await
        });
        let result = tokio::select! {
            result = work => result??,
            _ = shutdown_signal() => {
                // A Ctrl-C must not leave the record saying "running", nor anything alive.
                if let Some(t) = store.data().tasks.clone() {
                    t.stop_all();
                }
                store.data().inflight.kill_own();
                stop_sandbox_session(store.data().sandbox.clone()).await;
                let inflight = store.data().inflight.clone();
                sweep_with(&inflight).await;
                persist_meta(store.data(), "interrupted", None);
                return Err(anyhow!("interrupted by a signal"));
            }
        };
        // A session never ends with a live task behind it — command or sub-agent — including
        // the strays that left their process group.
        if let Some(t) = store.data().tasks.clone() {
            t.stop_all();
        }
        store.data().inflight.kill_own();
        stop_sandbox_session(store.data().sandbox.clone()).await;
        let inflight = store.data().inflight.clone();
        sweep_with(&inflight).await;
        match result {
            Ok(summary) => {
                persist_meta(store.data(), "done", Some(&summary));
                Ok(summary)
            }
            Err(reason) => {
                persist_meta(store.data(), "failed", Some(&reason));
                Err(anyhow!("the agent failed: {reason}"))
            }
        }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn explicit_shell_grant_is_required_to_disable_the_shell() {
        assert!(shell_allowed_value(None));
        assert!(shell_allowed_value(Some("1")));
        assert!(!shell_allowed_value(Some("0")));
        assert!(!shell_allowed_value(Some("false")));
        assert!(tool_bridge_command("limes-mcp list"));
        assert!(tool_bridge_command(
            "limes-mcp call github search '{\"q\":\"x\"}'"
        ));
        assert!(!tool_bridge_command("limes-mcp list; rm -rf /"));
        assert!(!tool_bridge_command("bash -lc 'limes-mcp list'"));
        assert!(!tool_bridge_command("limes-mcp call github search '$(id)'"));
    }

    #[test]
    fn forge_grant_defaults_on_and_denies_the_off_values() {
        assert!(forge_allowed_value(None));
        assert!(forge_allowed_value(Some("1")));
        assert!(forge_allowed_value(Some("true")));
        for denied in ["0", "false", "no", "off", " FALSE ", "Off"] {
            assert!(!forge_allowed_value(Some(denied)), "{denied:?}");
        }
        // The shell grant keeps the same spelling, legacy default included.
        assert!(shell_allowed_value(None));
        for denied in ["0", "false", "no", "off", " FALSE ", "Off"] {
            assert!(!shell_allowed_value(Some(denied)), "{denied:?}");
        }
    }

    #[test]
    fn direct_forge_is_only_the_first_token_by_basename() {
        assert!(direct_forge_command("limes-forge build my-tool"));
        assert!(direct_forge_command("  /usr/local/bin/limes-forge test my-tool"));
        assert!(direct_forge_command("./limes-forge --help"));
        assert!(direct_forge_command("limes-forge"));
        assert!(direct_forge_command("limes-forge\tbuild\t."));
        // Best-effort: not a shell parser and deliberately not a scan of the command.
        assert!(!direct_forge_command("echo limes-forge"));
        assert!(!direct_forge_command("limes-forge-wrapper build ."));
        assert!(!direct_forge_command("bash -lc 'limes-forge build .'"));
        assert!(!direct_forge_command("env limes-forge build ."));
        assert!(!direct_forge_command("limes-mcp call x y '{\"q\":\"limes-forge\"}'"));
        assert!(!direct_forge_command(""));
        assert!(!direct_forge_command("   "));
    }

    #[test]
    fn forge_refusal_names_the_grant_and_the_operator_action() {
        let message = forge_denied().to_string();
        assert!(message.contains("building a tool artifact"), "{message}");
        assert!(message.contains("forge capability"), "{message}");
        assert!(message.contains("allow_forge"), "{message}");
        assert!(message.contains("launch"), "{message}");
        assert!(message.contains("limes-forge"), "{message}");
    }

    #[test]
    fn permission_matrix_refuses_direct_forge_only_when_the_forge_grant_is_off() {
        use CommandDenial::{Forge, Shell};
        // Legacy/bare CLI: both grants default on, nothing is refused.
        assert_eq!(command_denial_from("limes-forge build .", true, true), None);
        assert_eq!(command_denial_from("echo hi", true, true), None);
        assert_eq!(command_denial_from("limes-mcp list", false, false), None);

        // Shell on, forge off: only a direct limes-forge command is refused.
        assert_eq!(
            command_denial_from("limes-forge build my-tool", true, false),
            Some(Forge)
        );
        assert_eq!(
            command_denial_from("/usr/local/bin/limes-forge test my-tool", true, false),
            Some(Forge)
        );
        assert_eq!(command_denial_from("echo building tools", true, false), None);
        assert_eq!(command_denial_from("echo limes-forge", true, false), None);
        assert_eq!(
            command_denial_from("limes-forge-wrapper build .", true, false),
            None
        );
        assert_eq!(
            command_denial_from("limes-mcp list", true, false),
            None,
            "the MCP bridge is always allowed when shell is on"
        );

        // Tool-first: only limes-mcp runs, regardless of the forge grant.
        assert_eq!(command_denial_from("limes-mcp list", false, true), None);
        assert_eq!(command_denial_from("limes-mcp list", false, false), None);
        assert_eq!(command_denial_from("echo nope", false, true), Some(Shell));
        assert_eq!(command_denial_from("echo nope", false, false), Some(Shell));
        assert_eq!(
            command_denial_from("limes-forge build .", false, true),
            Some(Shell),
            "tool-first refuses every non-bridge command, forge grant or not"
        );
        assert_eq!(
            command_denial_from("limes-forge build .", false, false),
            Some(Shell)
        );
    }

    use super::*;
    use crate::sandbox::Sandbox as _;
    use std::io::Write;

    fn tmp(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("limes-host-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write_lines(path: &Path, text: &str) {
        let mut file = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .unwrap();
        file.write_all(text.as_bytes()).unwrap();
    }

    #[test]
    fn a_burst_of_lines_is_delivered_one_per_call_in_order() {
        let dir = tmp("inbox-burst");
        let inbox = dir.join("inbox.jsonl");
        write_lines(&inbox, "one\ntwo\nthree\n");

        // The bug this guards: one drain advanced past every complete line while `recv`
        // returned only the first, so a burst delivered one message and silently dropped two.
        let mut offset = 0;
        assert_eq!(
            drain_inbox_line(&inbox, &mut offset).as_deref(),
            Some("one")
        );
        assert_eq!(
            drain_inbox_line(&inbox, &mut offset).as_deref(),
            Some("two")
        );
        assert_eq!(
            drain_inbox_line(&inbox, &mut offset).as_deref(),
            Some("three")
        );
        assert_eq!(drain_inbox_line(&inbox, &mut offset), None);
        assert_eq!(offset, fs::metadata(&inbox).unwrap().len());
        assert_eq!(
            drain_inbox_line(&inbox, &mut offset),
            None,
            "exhausted is stable"
        );

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn a_line_without_its_newline_waits_for_the_writer() {
        let dir = tmp("inbox-partial");
        let inbox = dir.join("inbox.jsonl");
        write_lines(&inbox, "done\nin pro");

        let mut offset = 0;
        assert_eq!(
            drain_inbox_line(&inbox, &mut offset).as_deref(),
            Some("done")
        );
        assert_eq!(
            drain_inbox_line(&inbox, &mut offset),
            None,
            "a partial line must not be consumed"
        );
        assert_eq!(
            offset,
            "done\n".len() as u64,
            "the offset stops at the last complete line"
        );

        write_lines(&inbox, "gress\n");
        assert_eq!(
            drain_inbox_line(&inbox, &mut offset).as_deref(),
            Some("in progress")
        );

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn blank_lines_cost_nothing_and_hide_no_message() {
        let dir = tmp("inbox-blank");
        let inbox = dir.join("inbox.jsonl");
        write_lines(&inbox, "\n  \nfirst\n\nsecond\n");

        let mut offset = 0;
        assert_eq!(
            drain_inbox_line(&inbox, &mut offset).as_deref(),
            Some("first")
        );
        assert_eq!(
            drain_inbox_line(&inbox, &mut offset).as_deref(),
            Some("second")
        );
        assert_eq!(drain_inbox_line(&inbox, &mut offset), None);

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn a_replaced_inbox_is_read_from_the_start() {
        let dir = tmp("inbox-replaced");
        let inbox = dir.join("inbox.jsonl");
        write_lines(&inbox, "a\nb\n");
        let mut offset = 0;
        assert_eq!(drain_inbox_line(&inbox, &mut offset).as_deref(), Some("a"));
        assert_eq!(drain_inbox_line(&inbox, &mut offset).as_deref(), Some("b"));

        // A writer that replaces the file leaves an offset the new file does not have.
        fs::write(&inbox, "c\n").unwrap();
        assert_eq!(drain_inbox_line(&inbox, &mut offset).as_deref(), Some("c"));

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn commands_get_their_memory_and_nothing_that_runs_or_pays_for_another_limes() {
        let mut command = Command::new("true");
        command_env(
            &mut command,
            Path::new("/tmp/limes-command-env"),
            Path::new("/tmp/limes-command-workdir"),
        );
        let envs: Vec<(String, Option<String>)> = command
            .as_std_mut()
            .get_envs()
            .map(|(name, value)| {
                (
                    name.to_string_lossy().into_owned(),
                    value.map(|v| v.to_string_lossy().into_owned()),
                )
            })
            .collect();
        let kept = |name: &str| envs.iter().any(|(k, v)| k == name && v.is_some());
        let removed = |name: &str| envs.iter().any(|(k, v)| k == name && v.is_none());

        assert!(
            kept("LIMES_TRANSCRIPT"),
            "a command edits the model's memory"
        );
        assert!(kept("LIMES_SESSION_DIR"));
        assert_eq!(
            envs.iter()
                .find(|(name, _)| name == "LIMES_WORKDIR")
                .and_then(|(_, value)| value.clone())
                .as_deref(),
            Some("/tmp/limes-command-workdir"),
            "LIMES_WORKDIR must name the directory the command actually runs in"
        );
        let transcript = envs
            .iter()
            .find(|(name, _)| name == "LIMES_TRANSCRIPT")
            .and_then(|(_, value)| value.clone())
            .expect("LIMES_TRANSCRIPT has a value");
        assert!(
            transcript.ends_with("memory/transcript.json"),
            "the command edits the canonical memory path: {transcript}"
        );
        // $LIMES_SESSION_DIR stays the session directory, not the memory directory: a command
        // can still see the rest of the session in the agent container.
        assert_eq!(
            session_env(Path::new("/tmp/limes-session")).1,
            "/tmp/limes-session"
        );
        for name in [
            "LIMES_INBOX",
            "LIMES_HUMAN_DIR",
            "LIMES_API_KEY",
            "LIMES_GATEWAY_KEY_FILE",
            "LIMES_PROVIDER_KEY",
            "LIMES_PROVIDER_KEY_FILE",
            "LIMES_LLM_PROXY",
            "LIMES_API_BASE",
            "LIMES_API_STYLE",
            "LIMES_MODEL",
            "LIMES_HOME",
            "LIMES_AGENT_COMPONENT",
        ] {
            assert!(removed(name), "{name} leaks into a command's environment");
        }
    }

    // ---- the transcript's move into `memory/` (M2/B6) --------------------------------

    #[cfg(unix)]
    #[test]
    fn a_pre_memory_transcript_is_moved_into_memory_and_the_old_name_becomes_a_link() {
        let dir = tmp("transcript-migration");
        let legacy = legacy_messages_path(&dir);
        fs::write(&legacy, "OLD TRANSCRIPT").unwrap();

        prepare_transcript(&dir).unwrap();

        assert_eq!(
            fs::read_to_string(messages_path(&dir)).unwrap(),
            "OLD TRANSCRIPT",
            "the old file was moved, not copied"
        );
        let meta = fs::symlink_metadata(&legacy).unwrap();
        assert!(
            meta.file_type().is_symlink(),
            "the legacy name is a compatibility symlink"
        );
        assert_eq!(
            fs::read_to_string(&legacy).unwrap(),
            "OLD TRANSCRIPT",
            "an older reader following transcript.json still sees the transcript"
        );

        // Idempotent: a second run start adopts nothing and keeps the link.
        prepare_transcript(&dir).unwrap();
        assert!(fs::symlink_metadata(&legacy)
            .unwrap()
            .file_type()
            .is_symlink());

        let _ = fs::remove_dir_all(dir);
    }

    #[cfg(unix)]
    #[test]
    fn migration_never_overwrites_the_memory_copy_with_a_stale_legacy_file() {
        let dir = tmp("transcript-no-clobber");
        fs::create_dir_all(dir.join(MEMORY_DIR)).unwrap();
        fs::write(messages_path(&dir), "MODEL EDIT").unwrap();
        fs::write(legacy_messages_path(&dir), "STALE COPY").unwrap();

        prepare_transcript(&dir).unwrap();

        assert_eq!(
            fs::read_to_string(messages_path(&dir)).unwrap(),
            "MODEL EDIT",
            "the file the model edits wins"
        );
        assert_eq!(
            fs::read_to_string(dir.join("transcript.json.pre-memory")).unwrap(),
            "STALE COPY",
            "the other copy is preserved, not deleted"
        );
        assert!(fs::symlink_metadata(legacy_messages_path(&dir))
            .unwrap()
            .file_type()
            .is_symlink());
        let _ = fs::remove_dir_all(dir);
    }

    #[cfg(unix)]
    #[test]
    fn an_identical_legacy_copy_from_a_bundle_is_dropped_not_kept_as_an_extra_version() {
        let dir = tmp("transcript-bundle");
        fs::create_dir_all(dir.join(MEMORY_DIR)).unwrap();
        fs::write(messages_path(&dir), "SAME TRANSCRIPT").unwrap();
        // What `limes ship`/`adopt` leaves behind: both names as regular files, same bytes.
        fs::write(legacy_messages_path(&dir), "SAME TRANSCRIPT").unwrap();

        prepare_transcript(&dir).unwrap();

        assert_eq!(
            fs::read_to_string(messages_path(&dir)).unwrap(),
            "SAME TRANSCRIPT"
        );
        assert!(!dir.join("transcript.json.pre-memory").exists());
        assert!(fs::symlink_metadata(legacy_messages_path(&dir))
            .unwrap()
            .file_type()
            .is_symlink());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn a_huge_output_is_capped_with_both_ends_kept_and_says_so() {
        let cap = 64;
        let head = "START\n";
        let tail = "\nTHE FAILURE";
        let middle = "x".repeat(10_000);
        let text = format!("{head}{middle}{tail}");

        let (capped, truncated) = cap_output(text.clone(), cap);
        assert!(truncated);
        assert!(capped.len() <= cap + truncation_marker(cap).len());
        assert!(
            capped.starts_with("START"),
            "the beginning is kept: {capped:?}"
        );
        assert!(
            capped.contains("[output truncated at 64 bytes]"),
            "the cut is never silent: {capped:?}"
        );
        assert!(
            capped.ends_with("THE FAILURE"),
            "the failure is kept: {capped:?}"
        );

        let (untouched, truncated) = cap_output(text.clone(), text.len());
        assert!(!truncated);
        assert_eq!(untouched, text);
    }

    #[test]
    fn a_capped_pipe_always_leaves_the_marker_even_when_the_text_fits() {
        // One pipe was capped while reading, yet the combined text now fits under the cap:
        // bytes were dropped, so the marker must still be there.
        let (text, truncated) = cap_pipe_output("short tail".to_string(), 1024, true);
        assert!(truncated);
        assert!(text.contains("[output truncated at 1024 bytes]"), "{text}");
        let (text, truncated) = cap_pipe_output("short".to_string(), 1024, false);
        assert!(!truncated);
        assert_eq!(text, "short");
    }

    #[test]
    fn a_capped_pipe_keeps_its_tail_and_reports_the_drop() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let body = format!("head-{}-tail-marker", "z".repeat(4096));
        let (bytes, truncated) =
            rt.block_on(async { read_pipe_capped(body.as_bytes(), 1024).await });
        assert!(truncated);
        assert!(bytes.len() <= 1024);
        let text = String::from_utf8_lossy(&bytes);
        assert!(text.starts_with("head-"), "{text}");
        assert!(text.ends_with("tail-marker"), "{text}");
    }

    // ---- the `local` backend of the Sandbox seam --------------------------------------

    /// A workdir and an existing session directory for a `LocalSandbox`.
    fn sandbox_dirs(tag: &str) -> (PathBuf, PathBuf) {
        let dir = tmp(tag);
        let session = dir.join("session");
        fs::create_dir_all(&session).unwrap();
        (dir, session)
    }

    #[test]
    fn shell_command_ends_with_bash_lc_and_the_shell_text() {
        // Whatever wrapper the environment selects (none, unshare, bwrap), the command is
        // still `bash -lc <shell>`: the wrapper is a prefix, not a replacement.
        let (dir, session) = sandbox_dirs("shell-command");
        let command = shell_command(&dir, &session, "printf hi").unwrap();
        let args: Vec<String> = command
            .as_std()
            .get_args()
            .map(|argument| argument.to_string_lossy().into_owned())
            .collect();
        assert!(
            args.ends_with(&["-lc".to_string(), "printf hi".to_string()]),
            "{args:?}"
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn local_sandbox_runs_a_command_in_the_session_workdir() {
        let (dir, session) = sandbox_dirs("sandbox-exec");
        let sandbox = crate::sandbox::LocalSandbox::new(&dir, &session);

        let result = sandbox.execute("printf hi".to_string(), 5).await.unwrap();
        assert_eq!(result.exit_code, 0);
        assert_eq!(result.output, "hi");
        assert!(!result.stopped_early);
        assert!(!result.truncated);

        // The command's environment is the one every command has always had: its memory
        // (`$LIMES_TRANSCRIPT`) and its session directory, nothing that runs or pays for
        // another `limes`.
        let result = sandbox
            .execute("printf %s \"$LIMES_SESSION_DIR\"".to_string(), 5)
            .await
            .unwrap();
        assert_eq!(result.output, session.display().to_string());
        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn local_sandbox_stops_early_on_output_like_the_executor_did() {
        let (dir, session) = sandbox_dirs("sandbox-until");
        let sandbox = crate::sandbox::LocalSandbox::new(&dir, &session);
        let result = sandbox
            .execute_until(
                "for i in 1 2 3 4 5; do echo line $i; sleep 0.2; done".to_string(),
                30,
                vec!["NEVER".to_string(), "line 2".to_string()],
                None,
            )
            .await
            .unwrap();
        assert!(result.stopped_early);
        assert!(result.output.contains("line 2"), "{:?}", result.output);
        assert!(
            result
                .output
                .contains("[stopped early: output matched \"line 2\"]"),
            "the guest renders only the output, so the marker must be in it: {:?}",
            result.output
        );
        // The host killed the shell, which is the long-standing "we stopped it" code.
        assert_eq!(result.exit_code, 124);
        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn local_sandbox_keeps_batch_order_and_independent_failures() {
        let (dir, session) = sandbox_dirs("sandbox-many");
        let sandbox = crate::sandbox::LocalSandbox::new(&dir, &session);
        let results = sandbox
            .execute_many(vec![
                crate::sandbox::Command::new("sleep 0.2; echo a", 10),
                crate::sandbox::Command::new("echo b", 10),
            ])
            .await;
        assert_eq!(results.len(), 2);
        assert_eq!(results[0].as_ref().unwrap().output, "a\n");
        assert_eq!(results[1].as_ref().unwrap().output, "b\n");

        // A failing command is its own slot; a non-zero exit is a result, not an error.
        let results = sandbox
            .execute_many(vec![
                crate::sandbox::Command::new("exit 3", 10),
                crate::sandbox::Command::new("echo ok", 10),
            ])
            .await;
        assert_eq!(results[0].as_ref().unwrap().exit_code, 3);
        assert_eq!(results[1].as_ref().unwrap().output, "ok\n");
        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn local_sandbox_ping_names_itself_and_unrouted_tasks_say_so() {
        let (dir, session) = sandbox_dirs("sandbox-ping");
        let sandbox = crate::sandbox::LocalSandbox::new(&dir, &session);
        let info = sandbox.ping().await.unwrap();
        assert_eq!(info.version, crate::sandbox::protocol::VERSION);
        assert_eq!(info.transport, "local");
        assert_eq!(
            info.session.as_deref(),
            Some(session.display().to_string().as_str())
        );

        // Nothing was in flight, so a session cancel has nothing to report and nothing to kill.
        assert_eq!(sandbox.cancel_session().await.unwrap(), 0);

        for error in [
            sandbox
                .spawn(crate::sandbox::SpawnSpec::shell("true", 1))
                .await
                .map(|_| ()),
            sandbox.poll(1).await.map(|_| ()),
            sandbox.wait(1, 1).await.map(|_| ()),
            sandbox.cancel(1).await.map(|_| ()),
            sandbox.all().await.map(|_| ()),
        ] {
            match error {
                Err(crate::sandbox::SandboxError::Unsupported(message)) => {
                    assert!(message.contains("in-process task table"), "{message}")
                }
                other => panic!("the local tasks seam must say it is not routed: {other:?}"),
            }
        }
        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn state_for_defaults_to_the_local_backend_and_refuses_unknown_modes() {
        // Env vars are process-global, so this test only reads them: it asserts the default
        // path, and an explicitly broken value is left to the e2e/CLI suite.
        let previous = std::env::var_os("LIMES_SANDBOX");
        std::env::remove_var("LIMES_SANDBOX");
        let (dir, session) = sandbox_dirs("sandbox-default");
        let state = state_for(
            session.clone(),
            "sandbox-default".into(),
            "task".into(),
            settings_for(false, &[]),
            crate::budget::TreeBudget::unlimited(),
            crate::sessions::Meta::new("sandbox-default", "task"),
        )
        .unwrap();
        assert_eq!(state.sandbox.label(), "local");
        assert_eq!(state.sandbox.describe(), "local");
        drop(state);
        match previous {
            Some(value) => std::env::set_var("LIMES_SANDBOX", value),
            None => std::env::remove_var("LIMES_SANDBOX"),
        }
        let _ = fs::remove_dir_all(dir);
    }

    // -- remote task ids and routing ------------------------------------------------

    /// A sandbox that owns a tiny in-memory task table, so the host's remote routing can be
    /// exercised without a provider or a wasmtime store.
    #[derive(Default)]
    struct FakeTaskSandbox {
        tasks: std::sync::Mutex<Vec<crate::sandbox::Task>>,
        cancelled: std::sync::atomic::AtomicUsize,
        /// The `workdir` of the last spawn, so routing tests can see it reached the backend.
        spawned_workdir: std::sync::Mutex<Option<Option<String>>>,
    }

    impl FakeTaskSandbox {
        fn task(&self, id: u32) -> Option<crate::sandbox::Task> {
            self.tasks
                .lock()
                .unwrap()
                .iter()
                .find(|task| task.id == id)
                .cloned()
        }

        fn set_state(&self, id: u32, state: crate::sandbox::TaskState) {
            let mut tasks = self.tasks.lock().unwrap();
            if let Some(task) = tasks.iter_mut().find(|task| task.id == id) {
                task.state = state;
            }
        }

        fn push(&self, id: u32) {
            self.tasks.lock().unwrap().push(crate::sandbox::Task {
                id,
                kind: crate::sandbox::TaskKind::Shell,
                state: crate::sandbox::TaskState::Running,
                at: format!("/work/.limes-tasks/{id}.out"),
            });
        }
    }

    impl crate::sandbox::Sandbox for FakeTaskSandbox {
        fn execute(
            &self,
            _shell: String,
            _timeout_s: u32,
        ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<crate::sandbox::ExecResult>>
        {
            Box::pin(async {
                Err(crate::sandbox::SandboxError::Unsupported(
                    "not used by this test".to_string(),
                ))
            })
        }

        fn execute_until(
            &self,
            _shell: String,
            _timeout_s: u32,
            _stop_on: Vec<String>,
            _hang_s: Option<u32>,
        ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<crate::sandbox::ExecResult>>
        {
            self.execute(String::new(), 0)
        }

        fn execute_stream(
            &self,
            _shell: String,
            _timeout_s: u32,
            _hang_s: Option<u32>,
        ) -> crate::sandbox::BoxFuture<
            '_,
            crate::sandbox::SandboxResult<crate::sandbox::CommandStream>,
        > {
            Box::pin(async {
                Err(crate::sandbox::SandboxError::Unsupported(
                    "not used by this test".to_string(),
                ))
            })
        }

        fn execute_many(
            &self,
            commands: Vec<crate::sandbox::Command>,
        ) -> crate::sandbox::BoxFuture<
            '_,
            Vec<crate::sandbox::SandboxResult<crate::sandbox::ExecResult>>,
        > {
            Box::pin(async move {
                commands
                    .into_iter()
                    .map(|_| {
                        Err(crate::sandbox::SandboxError::Unsupported(
                            "not used by this test".to_string(),
                        ))
                    })
                    .collect()
            })
        }

        fn spawn(
            &self,
            spec: crate::sandbox::SpawnSpec,
        ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<crate::sandbox::Task>>
        {
            // The fake backend hands out id 9, as a provider's ids start at 1.
            *self.spawned_workdir.lock().expect("spawned workdir") = Some(spec.workdir.clone());
            self.push(9);
            let task = self.task(9).expect("the fake task was just pushed");
            assert_eq!(spec.kind, crate::sandbox::TaskKind::Shell);
            Box::pin(async move { Ok(task) })
        }

        fn poll(
            &self,
            id: u32,
        ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<crate::sandbox::TaskState>>
        {
            let outcome = match self.task(id) {
                Some(task) => Ok(task.state),
                None => Err(crate::sandbox::SandboxError::Wire(
                    crate::sandbox::protocol::WireError::not_found(format!("no task {id}")),
                )),
            };
            Box::pin(async move { outcome })
        }

        fn wait(
            &self,
            id: u32,
            _timeout_s: u32,
        ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<crate::sandbox::TaskState>>
        {
            self.poll(id)
        }

        fn cancel(
            &self,
            id: u32,
        ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<crate::sandbox::TaskState>>
        {
            self.set_state(id, crate::sandbox::TaskState::Cancelled);
            self.poll(id)
        }

        fn all(
            &self,
        ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<Vec<crate::sandbox::Task>>>
        {
            let tasks = self.tasks.lock().unwrap().clone();
            Box::pin(async move { Ok(tasks) })
        }

        fn cancel_session(
            &self,
        ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<usize>> {
            self.cancelled
                .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Box::pin(async { Ok(1) })
        }

        fn ping(
            &self,
        ) -> crate::sandbox::BoxFuture<'_, crate::sandbox::SandboxResult<crate::sandbox::ServerInfo>>
        {
            Box::pin(async {
                Ok(crate::sandbox::ServerInfo {
                    version: crate::sandbox::protocol::VERSION,
                    transport: "fake".to_string(),
                    session: None,
                    uptime_ms: 0,
                })
            })
        }

        fn label(&self) -> &'static str {
            "fake-remote"
        }
    }

    #[test]
    fn remote_ids_cannot_collide_with_the_local_table() {
        // The local table is bounded well below the bit (`LIMES_MAX_TASKS` and `KEEP`), so a
        // local id never has the namespace bit set and a remote id always does. The mapped id
        // also stays inside positive `Int32`, because the guest reads ids as `Int32`.
        for local in 1..=64u32 {
            assert!(!is_remote_task_id(local), "local id {local} looks remote");
        }
        for remote in 1..=64u32 {
            let wit = remote_wit_id(remote).expect("a small backend id maps");
            assert!(is_remote_task_id(wit));
            assert_eq!(
                remote_task_id(wit),
                remote,
                "the backend id must survive the roundtrip"
            );
            assert_ne!(wit, remote, "a remote id must not alias its own raw value");
        }
        // A backend id that already uses the namespace bit cannot be mapped without aliasing.
        assert!(remote_wit_id(REMOTE_TASK_BIT).is_err());
        assert!(remote_wit_id(REMOTE_TASK_BIT | 7).is_err());
        assert!(REMOTE_TASK_BIT > 64);
        assert!(
            (REMOTE_TASK_BIT | 64) <= i32::MAX as u32,
            "a mapped id must survive the guest's Int32 reader"
        );
    }

    #[test]
    fn abi_shapes_mirror_the_backend_state() {
        assert!(matches!(
            abi_task_state(crate::sandbox::TaskState::Running),
            abi::TaskState::Running
        ));
        match abi_task_state(crate::sandbox::TaskState::Done {
            exit_code: Some(0),
            output: "/work/.limes-tasks/1.out".to_string(),
        }) {
            abi::TaskState::Done(result) => {
                assert_eq!(result.exit_code, Some(0));
                assert_eq!(result.output, "/work/.limes-tasks/1.out");
            }
            other => panic!("done must keep its result: {other:?}"),
        }
        assert!(matches!(
            abi_task_state(crate::sandbox::TaskState::Cancelled),
            abi::TaskState::Cancelled
        ));
        match abi_task_state(crate::sandbox::TaskState::Failed("boom".to_string())) {
            abi::TaskState::Failed(message) => assert_eq!(message, "boom"),
            other => panic!("failed must keep its message: {other:?}"),
        }
    }

    #[tokio::test]
    async fn remote_handles_are_mapped_routed_and_never_replayed() {
        let (dir, session) = sandbox_dirs("remote-tasks");
        let fake = std::sync::Arc::new(FakeTaskSandbox::default());
        let sandbox: std::sync::Arc<dyn crate::sandbox::Sandbox> = fake.clone();
        let map: RemoteTaskMap = std::sync::Arc::new(std::sync::Mutex::new(HashMap::new()));
        let exec_log = std::sync::Arc::new(crate::exec_log::ExecLog::for_session(&session));

        // spawn: the backend's id 9 becomes 0x8000_0009, and the log path is the backend's
        // absolute path, not a session-relative one.
        let handle = spawn_remote_shell(
            sandbox.clone(),
            map.clone(),
            exec_log,
            dir.clone(),
            Some("/work/sub".to_string()),
            "echo hi".to_string(),
            30,
        )
        .await
        .expect("a remote shell task");
        assert_eq!(
            fake.spawned_workdir.lock().expect("spawned workdir").clone(),
            Some(Some("/work/sub".to_string())),
            "a shell task workdir must reach the provider as its cwd"
        );
        // A relative remote workdir is refused: there is no provider workdir to resolve it
        // against, and the host creates nothing in the sandbox. Sandbox paths are POSIX, so
        // a Windows-style drive path is refused too, and whitespace is trimmed like local
        // task workdirs.
        assert!(remote_shell_workdir(Some("sub")).is_err());
        assert!(remote_shell_workdir(Some("C:\\work")).is_err());
        assert_eq!(remote_shell_workdir(Some("   ")).expect("blank"), None);
        assert_eq!(
            remote_shell_workdir(Some(" /work/sub ")).expect("an absolute path is accepted"),
            Some("/work/sub".to_string())
        );
        assert_eq!(handle.id, REMOTE_TASK_BIT | 9);
        assert_eq!(handle.at, "/work/.limes-tasks/9.out");
        assert!(matches!(handle.kind, abi::TaskKind::Shell));
        assert!(matches!(handle.state, abi::TaskState::Running));
        let record = map
            .lock()
            .unwrap()
            .get(&handle.id)
            .cloned()
            .expect("the mapping was stored");
        assert_eq!(record.remote_id, 9);
        assert_eq!(record.kind, crate::sandbox::TaskKind::Shell);
        assert_eq!(record.at, "/work/.limes-tasks/9.out");

        // poll / wait: both carry the backend id and answer in WIT shape.
        assert!(matches!(
            remote_poll(sandbox.clone(), map.clone(), handle.id)
                .await
                .expect("poll"),
            abi::TaskState::Running
        ));
        assert!(matches!(
            remote_wait(sandbox.clone(), map.clone(), handle.id, 1)
                .await
                .expect("wait"),
            abi::TaskState::Running
        ));

        // all: mapped ids, and only handles this process registered. A task the backend still
        // holds from an earlier host (id 42) must not appear.
        fake.push(42);
        let all = remote_all(sandbox.clone(), map.clone()).await;
        assert_eq!(
            all.len(),
            1,
            "unregistered backend tasks are not addressable: {all:?}"
        );
        assert_eq!(all[0].id, handle.id);
        assert_eq!(all[0].at, "/work/.limes-tasks/9.out");

        // cancel: reaches the backend's id and answers its state.
        assert!(matches!(
            remote_cancel(sandbox.clone(), map.clone(), handle.id)
                .await
                .expect("cancel"),
            abi::TaskState::Cancelled
        ));

        // An id this process never registered is "unknown task", with the restart caveat.
        let error = remote_poll(sandbox.clone(), map.clone(), REMOTE_TASK_BIT | 77)
            .await
            .expect_err("unknown remote id");
        assert!(error.contains("unknown task"), "{error}");
        assert!(error.contains("cannot be replayed"), "{error}");

        // A backend that lost a task it gave out (a restart) is the same "unknown task"
        // answer, not a raw `not-found` the guest cannot interpret.
        let stale: RemoteTaskMap = std::sync::Arc::new(std::sync::Mutex::new(HashMap::from([(
            REMOTE_TASK_BIT | 99,
            RemoteTask {
                remote_id: 99,
                kind: crate::sandbox::TaskKind::Shell,
                at: "/work/.limes-tasks/99.out".to_string(),
            },
        )])));
        let error = remote_poll(sandbox.clone(), stale, REMOTE_TASK_BIT | 99)
            .await
            .expect_err("the backend does not know 99");
        assert!(error.contains("unknown task"), "{error}");

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn a_human_stop_relabels_a_remote_kill_but_not_a_normal_command() {
        // `base` one below the current value means "the counter moved since the command
        // started" without touching the process-global counter from a test.
        let moved = human_stop_base().wrapping_sub(1);
        let killed = crate::sandbox::ExecResult {
            exit_code: 124,
            output: "partial\n\n[killed after 3s timeout]".to_string(),
            stopped_early: false,
            truncated: false,
        };
        let relabelled = apply_human_stop(killed.clone(), "opensandbox", moved);
        assert_eq!(relabelled.exit_code, 130);
        assert!(relabelled.stopped_early);
        assert_eq!(
            relabelled.output, "partial\n[stopped by the human]",
            "the deadline marker must not survive a person's stop, and the host adds no blank line"
        );

        // A stop that arrives after a normal command finished does not rewrite its answer.
        let normal = crate::sandbox::ExecResult {
            exit_code: 0,
            output: "done\n".to_string(),
            stopped_early: false,
            truncated: true,
        };
        let kept = apply_human_stop(normal.clone(), "opensandbox", moved);
        assert_eq!(kept, normal);

        // `local` already wrote its own marker; the host must not add a second one.
        assert_eq!(apply_human_stop(killed.clone(), "local", moved), killed);
        // No stop since the command started: the backend's answer stands.
        let untouched = crate::sandbox::ExecResult {
            exit_code: 124,
            output: "partial\n\n[killed after 3s timeout]".to_string(),
            stopped_early: false,
            truncated: false,
        };
        assert_eq!(
            apply_human_stop(untouched.clone(), "opensandbox", human_stop_base()),
            untouched
        );
    }

    // ---- richer stops, streaming and the live command log (WIT 0.3.0) -------------

    /// Poll `path` until it contains `needle`, or the bounded wait expires.
    async fn wait_for_contents(path: &Path, needle: &str, timeout: Duration) -> Option<String> {
        let deadline = Instant::now() + timeout;
        loop {
            if let Ok(text) = fs::read_to_string(path) {
                if text.contains(needle) {
                    return Some(text);
                }
            }
            if Instant::now() >= deadline {
                return None;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }

    /// Poll `path` until it exists and holds a parseable pid.
    /// Host pids with their cwd in `dir` that are still alive (not zombies).
    ///
    /// The command may run in its own user/PID namespace (`shell_prefix`'s `unshare -U -p`),
    /// so a pid the command itself reports (`$$`, `$!`) is namespace-local and cannot be
    /// checked against the host's `/proc`. The workdir is shared, so the processes that
    /// belong to this test are the ones whose cwd is `dir` on the host.
    fn live_pids_in_dir(dir: &Path) -> Vec<i32> {
        let want = fs::canonicalize(dir).unwrap_or_else(|_| dir.to_path_buf());
        let mut out = Vec::new();
        if let Ok(entries) = fs::read_dir("/proc") {
            for entry in entries.flatten() {
                let Some(pid) = entry
                    .file_name()
                    .to_str()
                    .and_then(|name| name.parse::<i32>().ok())
                else {
                    continue;
                };
                let Ok(cwd) = fs::read_link(entry.path().join("cwd")) else {
                    continue;
                };
                if cwd != want {
                    continue;
                }
                let stat = fs::read_to_string(entry.path().join("stat")).unwrap_or_default();
                let state = stat
                    .rsplit_once(')')
                    .and_then(|(_, rest)| rest.trim_start().chars().next())
                    .unwrap_or('?');
                if state != 'Z' {
                    out.push(pid);
                }
            }
        }
        out
    }

    async fn wait_for_live_pid_in_dir(dir: &Path, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        loop {
            if !live_pids_in_dir(dir).is_empty() {
                return true;
            }
            if Instant::now() >= deadline {
                return false;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }

    async fn wait_until_no_live_pid_in_dir(dir: &Path, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        loop {
            if live_pids_in_dir(dir).is_empty() {
                return true;
            }
            if Instant::now() >= deadline {
                return false;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }

    #[tokio::test]
    async fn execute_until_hang_stops_a_silent_command() {
        let (dir, session) = sandbox_dirs("watch-hang");
        let inflight = Inflight::new();
        let started = Instant::now();
        let outcome = run_shell_watch(
            &dir,
            "echo first; sleep 10",
            20,
            &[],
            Some(1),
            &inflight,
            &session,
        )
        .await
        .expect("the command starts");
        assert!(
            outcome.stopped_early,
            "a hang is stopped early: {outcome:?}"
        );
        assert_eq!(outcome.code, 124);
        assert!(outcome.output.contains("first"), "{:?}", outcome.output);
        assert!(
            outcome.output.contains("[stopped early: no output for 1s]"),
            "the hang marker is appended: {:?}",
            outcome.output
        );
        assert!(
            started.elapsed() < Duration::from_secs(8),
            "the hang watchdog did not fire promptly: {:?}",
            started.elapsed()
        );
        assert!(
            !live_log_path(&session).exists(),
            "the live log must be removed when the command ends"
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn plain_exec_deadline_timeout_keeps_partial_output() {
        let (dir, session) = sandbox_dirs("plain-timeout");
        let inflight = Inflight::new();
        let outcome = run_shell(&dir, "echo before; sleep 10", 1, &inflight, &session, true)
            .await
            .expect("the command starts");
        assert!(
            !outcome.stopped_early,
            "the model's own deadline is not an early stop: {outcome:?}"
        );
        assert_eq!(outcome.code, 124);
        // Output then marker, no blank line between them, one marker only: the command's
        // trailing newline is not doubled by the host.
        assert_eq!(outcome.output, "before\n[killed after 1s timeout]");
        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn execute_until_deadline_timeout_is_not_stopped_early() {
        let (dir, session) = sandbox_dirs("watch-timeout");
        let inflight = Inflight::new();
        let outcome = run_shell_watch(
            &dir,
            "echo before; sleep 10",
            1,
            &[],
            None,
            &inflight,
            &session,
        )
        .await
        .expect("the command starts");
        assert!(
            !outcome.stopped_early,
            "the model's own deadline is not an early stop: {outcome:?}"
        );
        assert_eq!(outcome.code, 124);
        assert!(outcome.output.contains("before"), "{:?}", outcome.output);
        assert!(
            outcome.output.contains("[killed after 1s timeout]"),
            "the deadline marker is the existing one: {:?}",
            outcome.output
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn execute_until_pattern_list_picks_the_first_listed_match() {
        let (dir, session) = sandbox_dirs("watch-pattern-order");
        let inflight = Inflight::new();
        // Both patterns are in the same chunk; the earlier one in the list wins even though
        // the other appears first in the text.
        let outcome = run_shell_watch(
            &dir,
            "printf 'beta alpha\\n'; sleep 10",
            20,
            &["alpha".to_string(), "beta".to_string()],
            None,
            &inflight,
            &session,
        )
        .await
        .expect("the command starts");
        assert!(outcome.stopped_early);
        assert_eq!(outcome.code, 124);
        assert!(
            outcome
                .output
                .contains("[stopped early: output matched \"alpha\"]"),
            "the first pattern in list order wins: {:?}",
            outcome.output
        );
        assert!(
            !outcome
                .output
                .contains("[stopped early: output matched \"beta\"]"),
            "{:?}",
            outcome.output
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn execute_until_keeps_the_live_log_while_the_command_runs() {
        let (dir, session) = sandbox_dirs("watch-live");
        let inflight = Inflight::new();
        let gate = dir.join("gate");
        let live = live_log_path(&session);
        let command = "printf 'watch-one\\n'; while [ ! -e gate ]; do sleep 0.05; done; printf 'watch-two\\n'";
        let workdir = dir.clone();
        let session_for_task = session.clone();
        let task = tokio::spawn(async move {
            run_shell_watch(
                &workdir,
                command,
                20,
                &[],
                None,
                &inflight,
                &session_for_task,
            )
            .await
        });
        let text = wait_for_contents(&live, "watch-one", Duration::from_secs(5))
            .await
            .expect("the live log holds the first chunk while the command still runs");
        assert!(text.starts_with("$ printf 'watch-one"), "header: {text:?}");
        assert!(!gate.exists(), "the command cannot have finished yet");
        fs::write(&gate, "").unwrap();
        let outcome = task.await.expect("task join").expect("command outcome");
        assert!(outcome.output.contains("watch-one") && outcome.output.contains("watch-two"));
        assert!(
            !live.exists(),
            "the live log is removed when the command ends"
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn plain_execute_publishes_the_live_log_and_removes_it() {
        let (dir, session) = sandbox_dirs("live-exec");
        let inflight = Inflight::new();
        let gate = dir.join("gate");
        let live = live_log_path(&session);
        let command =
            "printf 'live-one\\n'; while [ ! -e gate ]; do sleep 0.05; done; printf 'live-two\\n'";
        let workdir = dir.clone();
        let session_for_task = session.clone();
        let task = tokio::spawn(async move {
            run_shell(&workdir, command, 20, &inflight, &session_for_task, true).await
        });
        let text = wait_for_contents(&live, "live-one", Duration::from_secs(5))
            .await
            .expect("plain execute publishes live output while it runs");
        assert!(text.starts_with("$ printf 'live-one"), "header: {text:?}");
        assert!(!gate.exists());
        fs::write(&gate, "").unwrap();
        let outcome = task.await.expect("task join").expect("command outcome");
        assert!(outcome.output.contains("live-one") && outcome.output.contains("live-two"));
        assert!(
            !live.exists(),
            "the live log is removed when the command ends"
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn execute_stream_delivers_chunks_before_the_command_ends() {
        let (dir, session) = sandbox_dirs("stream-chunks");
        let sandbox = crate::sandbox::LocalSandbox::new(&dir, &session);
        let mut stream = sandbox
            .execute_stream(
                "printf 'chunk-one\\n'; while [ ! -e gate ]; do sleep 0.05; done; printf 'chunk-two\\n'"
                    .to_string(),
                20,
                None,
            )
            .await
            .expect("the stream starts");
        let first = tokio::time::timeout(Duration::from_secs(5), stream.recv())
            .await
            .expect("a first chunk in time")
            .expect("a first message");
        assert!(
            matches!(&first, crate::sandbox::StreamMsg::Chunk(text) if text.contains("chunk-one")),
            "the first chunk arrives before the end: {first:?}"
        );
        assert!(
            !dir.join("gate").exists(),
            "the command must still be running when the first chunk is read"
        );
        fs::write(dir.join("gate"), "").unwrap();
        let mut chunks = vec![match first {
            crate::sandbox::StreamMsg::Chunk(text) => text,
            other => panic!("unexpected first message {other:?}"),
        }];
        let mut finished = None;
        while let Some(message) = tokio::time::timeout(Duration::from_secs(10), stream.recv())
            .await
            .expect("the stream ends in time")
        {
            match message {
                crate::sandbox::StreamMsg::Chunk(text) => chunks.push(text),
                crate::sandbox::StreamMsg::Finished(result) => {
                    finished = Some(result);
                    break;
                }
                crate::sandbox::StreamMsg::Failed(message) => {
                    panic!("unexpected failure: {message}")
                }
            }
        }
        let joined: String = chunks.concat();
        assert!(
            joined.contains("chunk-one") && joined.contains("chunk-two"),
            "{joined:?}"
        );
        let finished = finished.expect("a terminal finished event");
        assert_eq!(finished.exit_code, 0);
        assert_eq!(finished.output, "chunk-one\nchunk-two\n");
        assert!(!finished.stopped_early);
        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn execute_stream_hang_reports_the_marker_and_exit_124() {
        let (dir, session) = sandbox_dirs("stream-hang");
        let sandbox = crate::sandbox::LocalSandbox::new(&dir, &session);
        let started = Instant::now();
        let mut stream = sandbox
            .execute_stream("echo s1; sleep 10".to_string(), 20, Some(1))
            .await
            .expect("the stream starts");
        let mut chunks = Vec::new();
        let mut finished = None;
        while let Some(message) = stream.recv().await {
            match message {
                crate::sandbox::StreamMsg::Chunk(text) => chunks.push(text),
                crate::sandbox::StreamMsg::Finished(result) => {
                    finished = Some(result);
                    break;
                }
                crate::sandbox::StreamMsg::Failed(message) => {
                    panic!("unexpected failure: {message}")
                }
            }
        }
        let finished = finished.expect("a terminal finished event");
        let joined = chunks.concat();
        assert!(
            joined.contains("s1"),
            "chunk before the hang is delivered: {joined:?}"
        );
        assert_eq!(finished.exit_code, 124);
        assert!(finished.stopped_early);
        assert!(finished.output.contains("s1"), "{:?}", finished.output);
        assert!(
            finished
                .output
                .contains("[stopped early: no output for 1s]"),
            "the hang marker is in the finished output: {:?}",
            finished.output
        );
        assert!(
            started.elapsed() < Duration::from_secs(8),
            "the hang watchdog did not fire promptly: {:?}",
            started.elapsed()
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn execute_stream_outer_error_when_the_command_cannot_start() {
        let (dir, session) = sandbox_dirs("stream-start-fail");
        let missing = dir.join("no-such-workdir");
        let sandbox = crate::sandbox::LocalSandbox::new(&missing, &session);
        let error = sandbox
            .execute_stream("echo hi".to_string(), 5, None)
            .await
            .expect_err("a spawn failure is the outer Err");
        assert!(
            matches!(error, crate::sandbox::SandboxError::Local(_)),
            "a start failure must be the outer Err, not a stream event: {error:?}"
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn execute_stream_reader_drop_kills_the_process_group() {
        let (dir, session) = sandbox_dirs("stream-drop-backend");
        let sandbox = crate::sandbox::LocalSandbox::new(&dir, &session);
        let mut stream = sandbox
            .execute_stream(
                "echo partial; sleep 30".to_string(),
                30,
                None,
            )
            .await
            .expect("the stream starts");
        assert!(
            wait_for_live_pid_in_dir(&dir, Duration::from_secs(5)).await,
            "the command is running in the workdir"
        );
        let mut seen = String::new();
        while !seen.contains("partial") {
            let message = tokio::time::timeout(Duration::from_secs(5), stream.recv())
                .await
                .expect("a chunk in time")
                .expect("a message");
            match message {
                crate::sandbox::StreamMsg::Chunk(text) => seen.push_str(&text),
                crate::sandbox::StreamMsg::Finished(result) => {
                    panic!("the command ended before the reader dropped: {result:?}")
                }
                crate::sandbox::StreamMsg::Failed(message) => {
                    panic!("unexpected failure: {message}")
                }
            }
        }
        // What the guest's stream.drop() does through the host producer.
        stream.cancel();
        let mut finished = None;
        while let Some(message) = tokio::time::timeout(Duration::from_secs(5), stream.recv())
            .await
            .expect("the dropped stream finishes in time")
        {
            match message {
                crate::sandbox::StreamMsg::Chunk(_) => continue,
                crate::sandbox::StreamMsg::Finished(result) => {
                    finished = Some(result);
                    break;
                }
                crate::sandbox::StreamMsg::Failed(message) => {
                    panic!("unexpected failure: {message}")
                }
            }
        }
        let finished = finished.expect("a terminal finished event");
        assert_eq!(finished.exit_code, 124);
        assert!(finished.stopped_early);
        assert!(finished.output.contains("partial"), "{:?}", finished.output);
        assert!(
            finished
                .output
                .contains("[stopped early: the reader stopped reading]"),
            "{:?}",
            finished.output
        );
        assert!(
            wait_until_no_live_pid_in_dir(&dir, Duration::from_secs(5)).await,
            "the dropped stream must kill the command's process group (live: {:?})",
            live_pids_in_dir(&dir)
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn stream_pump_forwards_events_and_records_the_command() {
        let dir = tmp("pump-ok");
        let session = dir.join("session");
        fs::create_dir_all(&session).unwrap();
        let shell = "echo hi".to_string();
        let exec_log = std::sync::Arc::new(crate::exec_log::ExecLog::for_session(&session));
        let journal = std::sync::Arc::new(crate::journal::Journal::for_session(&session));
        let live = LiveLogGuard::start(live_log_path(&session), &shell);
        let ctx = StreamPumpContext {
            call_id: "cmd-pump-ok".to_string(),
            shell: shell.clone(),
            workdir: dir.clone(),
            session: session.clone(),
            exec_log: exec_log.clone(),
            journal: Some(journal.clone()),
            backend: "local",
            stop_base: human_stop_base(),
            started: Instant::now(),
            inflight: None,
            live: Some(live),
        };
        let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
        let (cancel, _cancel_rx) = crate::sandbox::StreamCancel::new();
        let stream = crate::sandbox::CommandStream::new(rx, cancel);
        let (events_tx, mut events_rx) = tokio::sync::mpsc::unbounded_channel::<abi::ExecEvent>();
        let (_cancel_tx, cancel_rx) = tokio::sync::watch::channel(false);
        let pump = tokio::spawn(pump_command_stream(stream, events_tx, cancel_rx, ctx));

        tx.send(crate::sandbox::StreamMsg::Chunk("one\n".to_string()))
            .unwrap();
        let first = events_rx.recv().await.expect("first event");
        assert!(matches!(&first, abi::ExecEvent::Chunk(text) if text == "one\n"));
        let live_text = fs::read_to_string(live_log_path(&session)).unwrap();
        assert!(live_text.contains("$ echo hi"), "{live_text:?}");
        assert!(live_text.contains("one\n"), "{live_text:?}");

        tx.send(crate::sandbox::StreamMsg::Chunk("two\n".to_string()))
            .unwrap();
        tx.send(crate::sandbox::StreamMsg::Finished(
            crate::sandbox::ExecResult {
                exit_code: 0,
                output: "one\ntwo\n".to_string(),
                stopped_early: false,
                truncated: false,
            },
        ))
        .unwrap();
        drop(tx);
        let second = events_rx.recv().await.expect("second event");
        assert!(matches!(&second, abi::ExecEvent::Chunk(text) if text == "two\n"));
        let third = events_rx.recv().await.expect("terminal event");
        match third {
            abi::ExecEvent::Finished(result) => {
                assert_eq!(result.exit_code, 0);
                assert_eq!(result.output, "one\ntwo\n");
                assert!(!result.stopped_early);
            }
            other => panic!("expected a finished event, got {other:?}"),
        }
        tokio::time::timeout(Duration::from_secs(5), pump)
            .await
            .expect("the pump ends after the terminal event")
            .expect("pump join");

        assert!(
            !live_log_path(&session).exists(),
            "live log removed after the pump"
        );
        let exec_text = fs::read_to_string(crate::exec_log::path_for(&session)).unwrap();
        let entry: serde_json::Value = serde_json::from_str(exec_text.trim()).unwrap();
        assert_eq!(entry["kind"], "exec");
        assert_eq!(entry["shell"], "echo hi");
        assert_eq!(entry["exit"], 0);
        assert_eq!(entry["stopped_early"], false);
        assert_eq!(entry["truncated"], false);
        let last = fs::read_to_string(session.join("log").join("last-command.txt")).unwrap();
        assert!(last.contains("$ echo hi"), "{last:?}");
        assert!(last.contains("one\ntwo\n"), "{last:?}");
        let events = crate::journal::read(&session);
        let finished = events
            .iter()
            .find(|event| event["kind"] == "command.finished")
            .expect("a command.finished journal fact");
        assert_eq!(finished["data"]["stream"], true);
        assert_eq!(finished["data"]["exit_code"], 0);
        assert_eq!(finished["data"]["stopped_early"], false);
        assert!(finished["data"]["duration_ms"].as_u64().is_some());
        let _ = fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn stream_pump_records_reader_drop_and_kills_the_group() {
        let (dir, session) = sandbox_dirs("pump-drop");
        let sandbox = crate::sandbox::LocalSandbox::new(&dir, &session);
        let shell = "echo partial; sleep 30".to_string();
        let exec_log = std::sync::Arc::new(crate::exec_log::ExecLog::for_session(&session));
        let journal = std::sync::Arc::new(crate::journal::Journal::for_session(&session));
        let live = LiveLogGuard::start(live_log_path(&session), &shell);
        let ctx = StreamPumpContext {
            call_id: "cmd-pump-drop".to_string(),
            shell: shell.clone(),
            workdir: dir.clone(),
            session: session.clone(),
            exec_log: exec_log.clone(),
            journal: Some(journal.clone()),
            backend: "local",
            stop_base: human_stop_base(),
            started: Instant::now(),
            inflight: None,
            live: Some(live),
        };
        let stream = sandbox
            .execute_stream(shell.clone(), 30, None)
            .await
            .expect("the stream starts");
        let (events_tx, events_rx) = tokio::sync::mpsc::unbounded_channel::<abi::ExecEvent>();
        let (cancel_tx, cancel_rx) = tokio::sync::watch::channel(false);
        let pump = tokio::spawn(pump_command_stream(stream, events_tx, cancel_rx, ctx));
        // The producer is what the guest holds; dropping it is the guest's stream.drop().
        let producer = ExecStreamProducer {
            rx: events_rx,
            cancel: cancel_tx,
            done: false,
        };
        assert!(
            wait_for_live_pid_in_dir(&dir, Duration::from_secs(5)).await,
            "the command is running in the workdir"
        );
        wait_for_contents(&live_log_path(&session), "partial", Duration::from_secs(5))
            .await
            .expect("the pump saw the first chunk before the reader dropped");
        drop(producer);
        tokio::time::timeout(Duration::from_secs(5), pump)
            .await
            .expect("the pump ends after the reader dropped")
            .expect("pump join");
        assert!(
            wait_until_no_live_pid_in_dir(&dir, Duration::from_secs(5)).await,
            "the dropped reader must kill the command's process group (live: {:?})",
            live_pids_in_dir(&dir)
        );
        assert!(!live_log_path(&session).exists());

        let exec_text = fs::read_to_string(crate::exec_log::path_for(&session)).unwrap();
        let entry: serde_json::Value = serde_json::from_str(exec_text.trim()).unwrap();
        assert_eq!(entry["kind"], "exec");
        assert_eq!(entry["exit"], 124);
        assert_eq!(entry["stopped_early"], true);
        let last = fs::read_to_string(session.join("log").join("last-command.txt")).unwrap();
        assert!(last.contains("partial"), "{last:?}");
        assert!(
            last.contains("[stopped early: the reader stopped reading]"),
            "the reader-stopped marker is recorded: {last:?}"
        );
        let events = crate::journal::read(&session);
        let finished = events
            .iter()
            .find(|event| event["kind"] == "command.finished")
            .expect("a command.finished journal fact");
        assert_eq!(finished["data"]["stream"], true);
        assert_eq!(finished["data"]["exit_code"], 124);
        assert_eq!(finished["data"]["stopped_early"], true);
        let _ = fs::remove_dir_all(dir);
    }
}
