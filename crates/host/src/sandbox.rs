//! The execution-sandbox seam: where the guest's `work` import meets a process that actually
//! runs commands.
//!
//! # Why this module exists
//!
//! The wasm guest is handed five typed capabilities. One of them, `work`, is the only one
//! that touches the outside world through processes: `bash -lc` in the foreground and
//! background work. By default both are implemented in this process (`agent_host.rs` calls
//! `run_shell` / `run_shell_report`, `tasks.rs` owns the task table), which means a command
//! runs in the same container as `limes`, the gateway, the session directory and the
//! operator's mounts. That is the boundary this seam moves.
//!
//! ADR 0004 designed two ways to move it and chose the in-container one; ADR 0009 reopens
//! that choice with trigger 2, egress/isolation. The shape is:
//!
//! * the guest keeps the same WIT contract (`kernel/wit-agent/world.wit`);
//! * the host implements `Sandbox` instead of calling `run_shell` directly;
//! * `LocalSandbox` wraps the current in-process implementation, so behaviour is unchanged;
//! * a provider (`SandboxProvider`) opens a remote sandbox and returns a `Sandbox` the host
//!   drives exactly as it drives `local`. OpenSandbox is the first provider; the in-repo
//!   `sandboxd`/UDS backend that used to be `LIMES_SANDBOX=uds` was removed, not frozen.
//!
//! Nothing about the *task* is decided here. This module runs commands, reports exit codes
//! and output, and manages background handles; it never approves, rejects, re-writes or
//! truncates a task's policy. `Sandbox` is a transport-shaped seam, not a decider.
//!
//! # What is in this file
//!
//! * [`ExecResult`], [`Command`], [`TaskKind`], [`TaskState`], [`Task`] — the domain types,
//!   field-for-field copies of the WIT `work` records, so a backend never has to translate
//!   between two vocabularies.
//! * [`Sandbox`] — the async trait. Object-safe: `Box<dyn Sandbox>` / `Arc<dyn Sandbox>` is
//!   how `HostState` holds one.
//! * [`LocalSandbox`] — the in-process backend. Its `Sandbox` impl lives in `agent_host.rs`,
//!   next to the private `run_shell`/`run_shell_watch` it wraps unchanged, so `local` keeps
//!   today's behaviour byte for byte. Its background (`work.spawn`/`poll`/`wait`/`cancel`/
//!   `all`) methods are not used: the host serves background tasks from the in-process task
//!   table, and only shell tasks ever leave this process (through a provider's
//!   [`Sandbox::spawn`]).
//! * [`Isolation`], [`SandboxCapabilities`] — what a backend can actually do, declared rather
//!   than assumed. A provider must not lie; the host degrades on a `false` flag instead of
//!   discovering the limitation halfway through a session, and `limes doctor` prints it.
//! * [`SandboxProvider`] / [`SandboxSession`] — the provider SPI: session-scoped lifecycle
//!   around a [`Sandbox`]. This is the seam OpenSandbox / Agent Sandbox / E2B adapters plug
//!   into (see "Provider SPI" below); it does not change `HostState`, which still holds one
//!   `Arc<dyn Sandbox>` per session.
//! * [`MockSandbox`] / [`MockProvider`] — deterministic, scripted implementations for
//!   conformance tests, usable on every build (no `cfg(test)`), so the same suite can run
//!   against a real provider and against the mock.
//! * [`protocol`] — the shared coded-error vocabulary ([`protocol::ErrorCode`],
//!   [`protocol::WireError`]) and the backend revision every provider reports from
//!   [`Sandbox::ping`]. It is not a wire format: the old NDJSON codec was removed with the
//!   daemon backend.
//!
//! # Choosing a backend
//!
//! `LIMES_SANDBOX=local|auto|opensandbox` (unset/`local` is the default). `opensandbox` is
//! the first remote provider; `auto` picks OpenSandbox only when `OPENSANDBOX_ENDPOINT` is
//! set. `local` keeps today's behaviour and is the fallback every deployment can return to.
//! A remote backend runs foreground `work.execute*` calls and **shell** tasks; `work.*` for
//! **agent** tasks always runs a component in this process, whichever backend executes
//! commands. An unknown `LIMES_SANDBOX` value (including the removed `uds`) is a startup
//! error rather than a silent fallback: a run that believes it is isolated when it is not
//! would be worse than a run that refuses to start.
//!
//! # Provider SPI
//!
//! The provider design notes (out of tree) move remote execution out of this repository:
//! isolation, process lifecycle, warm pools and streaming are the job of a sandbox platform
//! (OpenSandbox on a single host, Kubernetes Agent Sandbox on K3s), not of a daemon we
//! maintain. The seam for that is [`SandboxProvider`]: it owns **session lifecycle** (create /
//! open / destroy) and returns a [`SandboxSession`], which is simply the session-scoped
//! [`Sandbox`] the host already knows how to drive. `HostState` does not change: it keeps
//! holding `Arc<dyn Sandbox>` and asks [`Sandbox::capabilities`] what the backend supports.
//!
//! Mapping an OpenSandbox provider onto this seam (the first real client):
//!
//! | seam | OpenSandbox |
//! |---|---|
//! | `SandboxProvider::open` | lifecycle `POST /v1/sandboxes` (image/template, env, volumes, resources, networkPolicy), poll `GET /v1/sandboxes/{id}` until `Running`, resolve the injected `execd` endpoint |
//! | `SandboxProvider::capabilities` | conservative, overridden by what the deployment configured (`secure_runtime` gVisor/Kata ⇒ [`Isolation::Gvisor`]/[`Isolation::Kata`], network policy, warm pool) |
//! | session end (`Drop`/`destroy`) | interrupt in-flight work, then `DELETE /v1/sandboxes/{id}` |
//! | `Sandbox::execute` | execd foreground `POST /command` (SSE), collect stdout/stderr and `execution_complete.exit_code` |
//! | `Sandbox::execute_until` | same stream, match any of `stop_on` (first listed match) or a `hang_s` silent window client-side, then `interrupt` |
//! | `Sandbox::execute_stream` | same stream, forward each SSE `stdout`/`stderr` text as a chunk, interrupt on reader drop/hang, end with one terminal event |
//! | `Sandbox::execute_many` | concurrent `/command` calls, collected in input order |
//! | `Sandbox::spawn`/`poll`/`wait`/`cancel`/`all` | execd background command + status/log cursor; task handles live host-side |
//! | `Sandbox::ping` | lifecycle/execd health |
//! | `cancel_session` | interrupt every command/task this session started; the sandbox is deleted on `Drop`/`destroy` |
//! | `$LIMES_TRANSCRIPT` / workdir | lifecycle create env + volumes, not provider policy |
//!
//! # Known WIT mismatches
//!
//! | # | Mismatch | Consequence here |
//! |---|---|---|
//! | 1 | `exec-result` has no `truncated` field (`exec_log::Entry` does) | [`ExecResult::truncated`] is host-only: `LocalSandbox` reports what its pipe cap saw; a provider reports `false` unless its API can say it |
//! | 2 | WIT has no session-wide cancel | [`Sandbox::cancel_session`] is a host-only lifecycle op (a person's stop, session end); it never reaches the guest contract |
//! | 3 | `work.execute` takes no workdir/env | the backend binds the workdir and env whitelist at session setup, so the guest cannot widen them; only `work.spawn` has a per-task `workdir`, passed as the provider `cwd` (a provider without `cwd` support keeps the session workdir) |
//! | 4 | `task.at` is "relative to the session" | a provider may answer an absolute path; the deployment must mount the workspace at the same path or `at` and what a command sees diverge |
//! | 5 | WIT errors are `string` only | coded backend errors ([`protocol::WireError`]) are flattened by [`SandboxError::to_wit_string`]; string matching on errors stays impossible by design |
//!
//! # TODOs owned by later tasks
//!
//! * Provider clients: `SandboxProvider` adapters (OpenSandbox first) and provider
//!   conformance against [`MockSandbox`]. `HostState` does not change for them.
//! * `agent_host.rs` owns `LocalSandbox`'s trait impl, so it can report
//!   [`SandboxCapabilities::local`] instead of the conservative default.
//! * [`LocalSandbox`] background work (`work.*`): the host routes it above the trait (agent
//!   tasks always local, shell tasks to the remote backend), so this backend still answers
//!   `unsupported`; if background work ever moves behind the trait, this wraps
//!   `tasks::Tasks` unchanged.

#![allow(dead_code)]

use std::collections::VecDeque;
use std::fmt;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::{Arc, Mutex};

/// A boxed, sendable future, so the trait stays object-safe without pulling in `async-trait`
/// (this crate has no such dependency, and the seam does not need one).
///
/// Implementors write `Box::pin(async move { ... })`; the lifetime is the caller's borrow
/// of the sandbox, so a backend may keep `&self` data alive across `.await`.
pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// The result type every [`Sandbox`] method returns.
pub type SandboxResult<T> = Result<T, SandboxError>;

/// Output cap for one command result. Commands may produce more; the log file keeps the rest
/// and the result is cut with a marker. A backend may declare its own ceiling in
/// [`SandboxCapabilities::max_output_bytes`].
pub const MAX_OUTPUT_BYTES: usize = 1 << 20;

// ---------------------------------------------------------------------------
// Domain types — field-for-field mirrors of `kernel/wit-agent/world.wit`
// ---------------------------------------------------------------------------

/// Mirrors WIT `work.exec-result`, plus one host-side bit the WIT record does not carry.
///
/// `exit_code` is the command's real exit code, or `124` when *the sandbox* killed it for a
/// deadline, and `stopped_early` says whether the caller's `stop_on` pattern matched (or the
/// host's brake fired) and the sandbox killed the group. `output` is merged
/// stdout+stderr, capped at [`MAX_OUTPUT_BYTES`].
///
/// `truncated` is the exception to "mirrors the WIT record": `exec-result` has no such field
/// (module docs, mismatch 1), but `exec_log::Entry` does and A7 wants a real flag. So it is an
/// internal, host-only bit: [`LocalSandbox`] reports what the pipe cap saw; a remote provider
/// reports `false` unless its API can say that its output was cut.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExecResult {
    pub exit_code: u32,
    pub output: String,
    pub stopped_early: bool,
    /// Host-only: output hit the cap and was cut; the WIT record cannot carry it.
    pub truncated: bool,
}

/// One item of a streaming command, field-for-field the WIT `exec-event` variant.
///
/// A [`CommandStream`] carries zero or more [`StreamMsg::Chunk`] values (output as it arrives,
/// raw UTF-8 lossy, not capped mid-stream) followed by exactly one terminal event:
/// [`StreamMsg::Finished`] when the backend has an [`ExecResult`], or [`StreamMsg::Failed`]
/// when the host lost the command after starting it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StreamMsg {
    Chunk(String),
    Finished(ExecResult),
    Failed(String),
}

/// The cancel side of a [`CommandStream`].
///
/// Cheap to clone and safe to signal from anywhere. Backends watch it to kill the command's
/// process group (or interrupt its remote execution); the host signals it when the guest drops
/// the stream or cancels a pending read. A `watch` channel rather than a bare flag so a pump
/// blocked in `select!` wakes up immediately.
#[derive(Debug, Clone)]
pub struct StreamCancel {
    tx: Arc<tokio::sync::watch::Sender<bool>>,
}

impl StreamCancel {
    /// Create a cancel signal and one receiver watching it.
    pub fn new() -> (Self, tokio::sync::watch::Receiver<bool>) {
        let (tx, rx) = tokio::sync::watch::channel(false);
        (Self { tx: Arc::new(tx) }, rx)
    }

    /// Signal that the reader stopped reading; idempotent.
    pub fn signal(&self) {
        let _ = self.tx.send(true);
    }

    /// Has the reader already stopped reading?
    pub fn is_signalled(&self) -> bool {
        *self.tx.borrow()
    }

    /// A fresh receiver that wakes when this signal is raised (or the sender is dropped).
    pub fn subscribe(&self) -> tokio::sync::watch::Receiver<bool> {
        self.tx.subscribe()
    }
}

impl Default for StreamCancel {
    fn default() -> Self {
        Self::new().0
    }
}

/// The host-owned read end of one streaming command.
///
/// `rx` yields the backend's [`StreamMsg`]s in order; `cancel` is the signal the reader sends
/// when it stops reading. Dropping the handle cancels the pump, so a guest that drops the
/// stream (or a `finish=true` read) stops the command's process group without any further
/// call. The host's pump may also call [`CommandStream::cancel`] explicitly while it keeps
/// the handle alive to receive the terminal event.
pub struct CommandStream {
    rx: tokio::sync::mpsc::UnboundedReceiver<StreamMsg>,
    cancel: StreamCancel,
}

impl CommandStream {
    /// Build a handle from the backend's receiver and cancel signal.
    pub fn new(rx: tokio::sync::mpsc::UnboundedReceiver<StreamMsg>, cancel: StreamCancel) -> Self {
        Self { rx, cancel }
    }

    /// The next message from the backend, or `None` once its sender is gone.
    pub async fn recv(&mut self) -> Option<StreamMsg> {
        self.rx.recv().await
    }

    /// Ask the backend to stop the command and finish the stream.
    pub fn cancel(&self) {
        self.cancel.signal();
    }

    /// Has the reader stopped reading?
    pub fn is_cancelled(&self) -> bool {
        self.cancel.is_signalled()
    }

    /// A fresh receiver for the cancel signal, for a backend pump that wants to select on it.
    pub fn subscribe_cancel(&self) -> tokio::sync::watch::Receiver<bool> {
        self.cancel.subscribe()
    }
}

impl Drop for CommandStream {
    fn drop(&mut self) {
        self.cancel.signal();
    }
}

impl fmt::Debug for CommandStream {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CommandStream")
            .field("cancelled", &self.is_cancelled())
            .finish()
    }
}

/// Mirrors WIT `work.command`: one element of `execute-many`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Command {
    pub shell: String,
    pub timeout_s: u32,
}

impl Command {
    pub fn new(shell: impl Into<String>, timeout_s: u32) -> Self {
        Self {
            shell: shell.into(),
            timeout_s,
        }
    }
}

/// Mirrors WIT `work.task-kind`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TaskKind {
    /// A `bash -lc` command: costs CPU, not tokens.
    Shell,
    /// Another instance of the agent: every turn is a model call.
    Agent,
}

impl TaskKind {
    /// The label the WIT record and task logs use.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Shell => "shell",
            Self::Agent => "agent",
        }
    }
}

/// Mirrors WIT `work.task-result`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TaskResult {
    /// Present for a shell task, absent for an agent task.
    pub exit_code: Option<u32>,
    /// The summary an agent task finished with, or the log path of a shell task.
    pub output: String,
}

/// Mirrors WIT `work.task-state`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TaskState {
    Running,
    Done {
        exit_code: Option<u32>,
        output: String,
    },
    Cancelled,
    Failed(String),
}

impl TaskState {
    /// True once the task can no longer change on its own.
    pub fn is_terminal(&self) -> bool {
        !matches!(self, Self::Running)
    }

    /// The WIT variant label, for logs and `at`-adjacent surfaces.
    pub fn label(&self) -> &'static str {
        match self {
            Self::Running => "running",
            Self::Done { .. } => "done",
            Self::Cancelled => "cancelled",
            Self::Failed(_) => "failed",
        }
    }
}

/// Mirrors WIT `work.task`. `at` is the log path (shell) or session directory (agent).
///
/// Backends may spell it differently, and the host passes each through unchanged:
/// [`LocalSandbox`] writes a path relative to the session (`log/tasks/<id>.out`, as the WIT
/// text says), while a remote provider may answer with an absolute path inside its own
/// sandbox. That is module mismatch 4: the deployment must mount the workspace at the same
/// path on both sides, so the path a guest reads with an ordinary command names the same
/// file.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Task {
    pub id: u32,
    pub kind: TaskKind,
    pub state: TaskState,
    pub at: String,
}

/// Mirrors WIT `work.spawn`'s arguments, with the same invariants.
///
/// `harness` is required for an [`TaskKind::Agent`] task and forbidden for
/// [`TaskKind::Shell`] — [`SpawnSpec::validate`] enforces that before the spec reaches a
/// backend, so a backend and the in-process task table agree on what a legal spawn is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SpawnSpec {
    pub kind: TaskKind,
    /// The shell line for a shell task, the task text for an agent task.
    pub spec: String,
    /// Deadline for a shell task's process group; ignored for agents.
    pub timeout_s: Option<u32>,
    /// For a shell or agent task: where its commands run instead of the parent's workdir.
    /// Local mode resolves a relative path against the session workdir and creates it; a
    /// remote backend receives it as the provider `cwd`.
    pub workdir: Option<String>,
    /// For an agent task: which loop (from `state.settings().harnesses`) runs it.
    pub harness: Option<String>,
}

impl SpawnSpec {
    /// A shell task, as `work.spawn(kind=shell, ...)` builds one.
    pub fn shell(shell: impl Into<String>, timeout_s: u32) -> Self {
        Self {
            kind: TaskKind::Shell,
            spec: shell.into(),
            timeout_s: Some(timeout_s),
            workdir: None,
            harness: None,
        }
    }

    /// An agent task; the harness is required, so it is not optional here.
    pub fn agent(
        task: impl Into<String>,
        harness: impl Into<String>,
        workdir: Option<String>,
    ) -> Self {
        Self {
            kind: TaskKind::Agent,
            spec: task.into(),
            timeout_s: None,
            workdir,
            harness: Some(harness.into()),
        }
    }

    /// Enforce the WIT invariants this spec mirrors (module docs, mismatch 4's sibling rule:
    /// an agent task needs a harness, a shell task must not carry one).
    pub fn validate(&self) -> SandboxResult<()> {
        match self.kind {
            TaskKind::Shell if self.harness.is_some() => Err(SandboxError::Unsupported(
                "a shell task has no harness of its own; drop the field".to_string(),
            )),
            TaskKind::Agent if self.harness.is_none() => Err(SandboxError::Unsupported(
                "an agent task needs a \"harness\" naming one of the loops this run offers"
                    .to_string(),
            )),
            _ => Ok(()),
        }
    }
}

/// What [`Sandbox::ping`] answers with: enough for `limes doctor` to print which backend is
/// in use without guessing, and for a client to notice a version skew before running anything.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServerInfo {
    /// The backend API revision this host speaks (module [`protocol::VERSION`]).
    pub version: u16,
    /// A label for where the backend lives (`"local"`, `"opensandbox"`, `"mock"`) — not a
    /// routing decision.
    pub transport: String,
    /// The session the backend serves, if it is bound to one.
    pub session: Option<String>,
    /// Milliseconds since the backend started; monotonic, for diagnostics only (0 when the
    /// backend has no separate process to time).
    pub uptime_ms: u64,
}

// ---------------------------------------------------------------------------
// Errors
// ---------------------------------------------------------------------------

/// What a backend answers with. The WIT contract only has `result<_, string>`, so this type
/// is internal vocabulary that the host flattens with [`SandboxError::to_wit_string`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SandboxError {
    /// The backend reported a coded failure (see [`protocol::WireError`]).
    Wire(protocol::WireError),
    /// The backend or its transport is gone, or it is not wired up yet.
    Unavailable(String),
    /// This backend cannot express the operation at all (e.g. an agent task on a backend
    /// that only runs commands); the caller should surface it as a bad request, not retry it.
    Unsupported(String),
    /// In-process execution failed before/around spawning the command.
    Local(String),
}

impl SandboxError {
    /// Render for the guest. `result<_, string>` is all the WIT gives; coded failures keep
    /// their label so the text stays branchable for a reader (module docs, mismatch 5).
    pub fn to_wit_string(&self) -> String {
        match self {
            Self::Wire(w) => format!("{}: {}", w.code.label(), w.message),
            Self::Unavailable(message) | Self::Unsupported(message) | Self::Local(message) => {
                message.clone()
            }
        }
    }
}

impl fmt::Display for SandboxError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.to_wit_string())
    }
}

impl std::error::Error for SandboxError {}

impl From<protocol::WireError> for SandboxError {
    fn from(value: protocol::WireError) -> Self {
        Self::Wire(value)
    }
}

// ---------------------------------------------------------------------------
// Capabilities — what a backend can do, declared instead of assumed
// ---------------------------------------------------------------------------

/// The isolation a backend actually gives a command.
///
/// `Unknown` is the honest default for backends that cannot name their boundary (the
/// in-process [`LocalSandbox`], a mock, a provider whose runtime was not configured).
/// `Container` is a shared-kernel container (Docker/Podman/OpenSandbox `docker` runtime);
/// the rest are the stronger boundaries a provider may report.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum Isolation {
    /// Shared-kernel container (Docker, Podman, OpenSandbox `runtime.type=docker`).
    Container,
    /// gVisor (`runsc`) user-space kernel.
    Gvisor,
    /// Kata Containers microVM.
    Kata,
    /// Firecracker / libkrun style microVM (E2B, microsandbox).
    Microvm,
    /// The backend does not declare a boundary. Consumers must not assume one.
    #[default]
    Unknown,
}

impl Isolation {
    /// The lowercase label `limes doctor` and logs print.
    pub fn label(self) -> &'static str {
        match self {
            Self::Container => "container",
            Self::Gvisor => "gvisor",
            Self::Kata => "kata",
            Self::Microvm => "microvm",
            Self::Unknown => "unknown",
        }
    }
}

/// What a [`Sandbox`] backend can do.
///
/// This is a declaration, not a promise the host can verify: a provider must not set a flag
/// it cannot honour, because the host uses it to choose behaviour (and `limes doctor` to
/// explain a deployment). Flags are deliberately booleans with a **conservative default**
/// (`false`), so a backend that does not override [`Sandbox::capabilities`] is treated as
/// unable rather than assumed capable.
///
/// * `supports_streaming` — `execute_until` can match `stop_on` against output as it arrives
///   (rather than only after the command exits) and `execute_stream` can deliver output
///   chunks before the command ends.
/// * `supports_kill_group` — `cancel`/a deadline kills the whole process tree, not just the
///   top process.
/// * `supports_persistent_fs` — files written by one command are visible to the next.
/// * `supports_volume` — the workspace / `memory/` transcript directory can be mounted, so
///   the host does not have to copy files in or out.
/// * `supports_background_tasks` — `spawn`/`poll`/`wait`/`cancel` are native, not emulated by
///   the host.
/// * `supports_warm_pool` — sessions can be claimed from a pre-warmed pool (fast start).
/// * `max_timeout_s` / `max_output_bytes` — the backend's own ceiling. `None` means the
///   backend declares **no limit**, not that it is unlimited: a caller that needs a bound
///   should still pass one. Values are advisory; the backend clamps, it does not refuse.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SandboxCapabilities {
    pub supports_streaming: bool,
    pub supports_kill_group: bool,
    pub supports_persistent_fs: bool,
    pub supports_volume: bool,
    pub supports_background_tasks: bool,
    pub supports_warm_pool: bool,
    pub isolation: Isolation,
    pub max_timeout_s: Option<u32>,
    pub max_output_bytes: Option<usize>,
}

impl Default for SandboxCapabilities {
    fn default() -> Self {
        Self::conservative()
    }
}

impl SandboxCapabilities {
    /// The default: assume nothing. This is what a backend that does not override
    /// [`Sandbox::capabilities`] reports.
    pub const fn conservative() -> Self {
        Self {
            supports_streaming: false,
            supports_kill_group: false,
            supports_persistent_fs: false,
            supports_volume: false,
            supports_background_tasks: false,
            supports_warm_pool: false,
            isolation: Isolation::Unknown,
            max_timeout_s: None,
            max_output_bytes: None,
        }
    }

    /// What [`LocalSandbox`] actually does: in-process commands in this container.
    ///
    /// `agent_host.rs` owns the trait impl (next to the private `run_shell` functions it
    /// wraps), so it can override [`Sandbox::capabilities`] with this value; until it does,
    /// the conservative default is reported.
    pub const fn local() -> Self {
        Self {
            supports_streaming: true,
            supports_kill_group: true,
            supports_persistent_fs: true,
            supports_volume: false,
            supports_background_tasks: false,
            supports_warm_pool: false,
            isolation: Isolation::Unknown,
            max_timeout_s: None,
            max_output_bytes: Some(MAX_OUTPUT_BYTES),
        }
    }

    /// Builder shorthand: set the isolation while keeping the rest.
    pub fn with_isolation(mut self, isolation: Isolation) -> Self {
        self.isolation = isolation;
        self
    }

    /// Builder shorthand: declare the backend's own output ceiling.
    pub fn with_max_output(mut self, bytes: usize) -> Self {
        self.max_output_bytes = Some(bytes);
        self
    }
}

// ---------------------------------------------------------------------------
// The trait
// ---------------------------------------------------------------------------

/// One execution backend: the only thing the host's `work` implementation needs to know
/// about *where* a command runs.
///
/// The methods mirror the WIT imports one-for-one, in the same order, with the same argument
/// meaning, so an adapter is a rename rather than a redesign. `cancel_session` and `ping`
/// are host-only lifecycle ops (they have no WIT counterpart; module docs, mismatch 2).
///
/// Object-safe by construction (`Box::pin(async move { .. })` in every implementation), so
/// `HostState` can hold `Arc<dyn Sandbox>` and pick `local` or a provider session at startup.
///
/// # Contract
///
/// * The sandbox runs commands in the session's workdir and environment whitelist; it does
///   not choose them (module docs, mismatch 3).
/// * Deadlines are enforced by the backend's clock; exit code `124` + `stopped_early` is the
///   "we killed it" convention.
/// * [`Sandbox::wait`] returns `Running` on its own timeout — never an error for that case.
/// * A backend may return [`SandboxError::Unavailable`] for a dead transport; it must not
///   pretend a task is still `Running` once it can no longer know.
/// * Background tasks outlive one call but not the session: [`Sandbox::cancel_session`]
///   interrupts work when a person asks; the backend's `Drop`/`destroy` is the session-end
///   teardown.
pub trait Sandbox: Send + Sync {
    /// WIT `work.execute`: `bash -lc` in the session workdir.
    fn execute(&self, shell: String, timeout_s: u32) -> BoxFuture<'_, SandboxResult<ExecResult>>;

    /// WIT `work.execute-until`: stop the command the moment its output contains any pattern
    /// in `stop_on` (the first pattern in list order that appears wins), or when it has
    /// produced no output for `hang_s` seconds, and return the partial output with
    /// `stopped_early = true` and exit code 124. An empty `stop_on` with no `hang_s` is
    /// [`Sandbox::execute`].
    fn execute_until(
        &self,
        shell: String,
        timeout_s: u32,
        stop_on: Vec<String>,
        hang_s: Option<u32>,
    ) -> BoxFuture<'_, SandboxResult<ExecResult>>;

    /// WIT `work.execute-stream`: start the command and return its event stream.
    ///
    /// `Err` means the command could not start at all (shell denied, spawn failure, sandbox
    /// unavailable). Once `Ok` is returned, output arrives as [`StreamMsg::Chunk`] values and
    /// exactly one terminal [`StreamMsg::Finished`] or [`StreamMsg::Failed`] follows.
    /// Dropping the returned [`CommandStream`] — or calling [`CommandStream::cancel`] — stops
    /// the command's process group, and the backend reports that as a `Finished` result with
    /// `stopped_early = true`, exit code 124, and the reader-stopped marker.
    fn execute_stream(
        &self,
        shell: String,
        timeout_s: u32,
        hang_s: Option<u32>,
    ) -> BoxFuture<'_, SandboxResult<CommandStream>>;

    /// WIT `work.execute-many`: run concurrently, return in input order; each item is
    /// independently `Ok`/`Err`.
    fn execute_many(&self, commands: Vec<Command>)
        -> BoxFuture<'_, Vec<SandboxResult<ExecResult>>>;

    /// WIT `work.spawn`: start background work, return its handle immediately.
    fn spawn(&self, spec: SpawnSpec) -> BoxFuture<'_, SandboxResult<Task>>;

    /// WIT `work.poll`: read the state without blocking.
    fn poll(&self, id: u32) -> BoxFuture<'_, SandboxResult<TaskState>>;

    /// WIT `work.wait`: block up to `timeout_s`, then answer `Running` if it has not ended.
    fn wait(&self, id: u32, timeout_s: u32) -> BoxFuture<'_, SandboxResult<TaskState>>;

    /// WIT `work.cancel`: kill the process group (or stop the sub-agent), return its state.
    fn cancel(&self, id: u32) -> BoxFuture<'_, SandboxResult<TaskState>>;

    /// WIT `work.all`: every handle this session ever made, in creation order.
    fn all(&self) -> BoxFuture<'_, SandboxResult<Vec<Task>>>;

    /// Host-only: kill everything this session started. Returns how many were stopped.
    /// This is what makes `limes stop` a signal rather than a writable file (A5).
    fn cancel_session(&self) -> BoxFuture<'_, SandboxResult<usize>>;

    /// Host-only: handshake/health for session start and `limes doctor`.
    fn ping(&self) -> BoxFuture<'_, SandboxResult<ServerInfo>>;

    /// A short backend label for logs and `limes doctor`: `"local"` or `"opensandbox"`.
    ///
    /// Synchronous and infallible on purpose: a diagnostic must be able to name the backend
    /// even when the backend is unreachable.
    fn label(&self) -> &'static str;

    /// What this backend can do. Provided, and conservative: an implementation that has not
    /// thought about capabilities inherits "none of the optional ones", which is safe. A
    /// provider adapter overrides it with what its deployment actually configured.
    fn capabilities(&self) -> SandboxCapabilities {
        SandboxCapabilities::conservative()
    }

    /// One line naming where this backend is (`local`, `opensandbox:http://…`).
    fn describe(&self) -> String {
        self.label().to_string()
    }
}

// ---------------------------------------------------------------------------
// Provider SPI — lifecycle around a session-scoped Sandbox
// ---------------------------------------------------------------------------

/// One opened provider session: the session-scoped [`Sandbox`] the host drives.
///
/// A type alias, not a wrapper: the host only ever needs the trait object, and a provider
/// that wants to hand back more (endpoint, sandbox id) keeps it in its own type behind the
/// `Arc`. Provider-level capabilities come from [`SandboxProvider::capabilities`]; the
/// session reports its own via [`Sandbox::capabilities`], which may be narrower (a template
/// without a volume, for example).
pub type SandboxSession = Arc<dyn Sandbox>;

/// A sandbox **provider**: the session-lifecycle seam between the host and a sandbox platform.
///
/// The host asks a provider to [`open`](SandboxProvider::open) one session for one human task
/// and then drives the returned [`Sandbox`] exactly as it drives `local` — no host-side
/// change is needed to switch providers. `label`/`capabilities` are provider-level (they
/// describe the deployment, and are what `limes doctor` prints before a session exists).
///
/// The trait is deliberately tiny in M1-C: no `SandboxSpec` type yet because the first
/// client (OpenSandbox, task M1-C2) is configured from its own environment
/// (`OPENSANDBOX_ENDPOINT`, image, volumes, runtime policy). When a second provider needs a
/// data-driven spec, it grows here rather than in `HostState`.
///
/// # Contract
///
/// * `open` returns a session bound to one task; the provider owns its lifecycle and destroys
///   it when the host drops/tears down the session (`cancel_session` only interrupts work;
///   `Drop`/`destroy` is the teardown).
/// * A provider that cannot open must return [`SandboxError::Unavailable`] — not a mock or a
///   silent `local` fallback: a run that believes it is isolated when it is not is worse
///   than one that refuses to start (same rule as `LIMES_SANDBOX` selection).
/// * `capabilities` is honest and conservative; see [`SandboxCapabilities`].
///
/// # OpenSandbox mapping (normative sketch for task M1-C2)
///
/// | seam | OpenSandbox |
/// |---|---|
/// | `open` | `POST /v1/sandboxes` with image/template, env (`$LIMES_TRANSCRIPT`, workdir), volumes, resources, `networkPolicy`, `secureRuntime`; poll `GET /v1/sandboxes/{id}` until `Running`; resolve the injected `execd` endpoint (HTTP :44772, optional `X-EXECD-ACCESS-TOKEN`) |
/// | returned session | a thin client over execd: `/command` (foreground SSE), background commands + status/log cursor, `interrupt` |
/// | `capabilities` | container unless `secure_runtime` says gVisor/Kata; streaming/background/kill-group true when execd supports `interrupt`; warm pool when the runtime provides one |
/// | session teardown | interrupt in-flight commands, then `DELETE /v1/sandboxes/{id}` (TTL as a backstop) |
pub trait SandboxProvider: Send + Sync {
    /// A short provider label for logs and `limes doctor`: `"local"`, `"opensandbox"`,
    /// `"agent-sandbox"`.
    fn label(&self) -> &'static str;

    /// What the deployment this provider talks to supports. Same honesty rule as
    /// [`Sandbox::capabilities`].
    fn capabilities(&self) -> SandboxCapabilities;

    /// Open one session-scoped backend, or fail if the provider cannot (never fall back
    /// silently).
    fn open(&self) -> BoxFuture<'_, SandboxResult<SandboxSession>>;

    /// One line naming the provider and its endpoint, for diagnostics.
    fn describe(&self) -> String {
        self.label().to_string()
    }
}

// ---------------------------------------------------------------------------
// MockSandbox / MockProvider — deterministic backends for conformance tests
// ---------------------------------------------------------------------------

/// One recorded call into a [`MockSandbox`], in invocation order. Tests assert on these to
/// check what the host asked for, not just what it got back.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MockCall {
    Execute {
        shell: String,
        timeout_s: u32,
    },
    ExecuteUntil {
        shell: String,
        timeout_s: u32,
        stop_on: Vec<String>,
        hang_s: Option<u32>,
    },
    ExecuteStream {
        shell: String,
        timeout_s: u32,
        hang_s: Option<u32>,
    },
    ExecuteMany {
        commands: Vec<Command>,
    },
    Spawn {
        spec: SpawnSpec,
    },
    Poll {
        id: u32,
    },
    Wait {
        id: u32,
        timeout_s: u32,
    },
    Cancel {
        id: u32,
    },
    All,
    CancelSession,
    Ping,
}

/// A deterministic, scripted [`Sandbox`] for conformance tests.
///
/// Every method returns a scripted result when one was pushed for it, and a documented
/// deterministic fallback otherwise. It is thread-safe (`Mutex` state) and available on every
/// build, so one conformance suite can drive the mock and a real provider through the same
/// assertions.
///
/// Scripting consumes results in FIFO order per operation: `execute` pops the `script_exec`
/// queue, `execute_until` the `script_until` queue, each `execute_many` call one entry of the
/// `script_many` queue (the scripted vector must have one item per command), `execute_stream`
/// the `script_stream` queue, and `poll`/`wait` each pop one entry of the `script_task_state`
/// queue. An exhausted queue falls back to the deterministic default; it never panics.
///
/// Fallbacks: `execute`/`execute_until`/`execute_many` answer exit `0` with
/// `"mock: <shell>\n"`; `execute_stream` yields one `Finished` with that result;
/// `spawn` allocates ids from `1`, state `Running`, `at =
/// "mock:tasks/<id>.out"`; `poll`/`wait` answer the task's current state (so a freshly
/// spawned task stays `Running` unless a state is scripted); `cancel` answers `Cancelled`;
/// unknown ids are a `not-found` coded error ([`protocol::WireError`]); `cancel_session`
/// cancels every `Running` task and returns how many it stopped; `ping` reports
/// [`protocol::VERSION`], transport `"mock"`.
#[derive(Debug)]
pub struct MockSandbox {
    label: &'static str,
    capabilities: SandboxCapabilities,
    inner: Mutex<MockState>,
}

#[derive(Debug, Default)]
struct MockState {
    exec: VecDeque<ExecResult>,
    until: VecDeque<ExecResult>,
    streams: VecDeque<SandboxResult<Vec<StreamMsg>>>,
    many: VecDeque<Vec<SandboxResult<ExecResult>>>,
    task_states: VecDeque<TaskState>,
    tasks: Vec<Task>,
    next_task_id: u32,
    cancelled_sessions: usize,
    calls: Vec<MockCall>,
}

impl MockSandbox {
    /// A mock with label `"mock"` and conservative capabilities.
    pub fn new() -> Self {
        Self::with_label("mock")
    }

    /// A mock with a custom backend label (the value [`Sandbox::label`] returns).
    pub fn with_label(label: &'static str) -> Self {
        Self {
            label,
            capabilities: SandboxCapabilities::conservative(),
            inner: Mutex::new(MockState::default()),
        }
    }

    /// A mock that declares these capabilities; this is what `limes doctor`/conformance
    /// checks read through [`Sandbox::capabilities`].
    pub fn with_capabilities(capabilities: SandboxCapabilities) -> Self {
        Self {
            label: "mock",
            capabilities,
            inner: Mutex::new(MockState::default()),
        }
    }

    /// Script the next `execute` result.
    pub fn script_exec(self, result: ExecResult) -> Self {
        self.lock().exec.push_back(result);
        self
    }

    /// Script the next `execute_until` result.
    pub fn script_until(self, result: ExecResult) -> Self {
        self.lock().until.push_back(result);
        self
    }

    /// Script the next `execute_stream` sequence: the messages the returned
    /// [`CommandStream`] yields, in order. A sequence normally ends with one
    /// [`StreamMsg::Finished`] or [`StreamMsg::Failed`]; a sequence that ends without a
    /// terminal event is still delivered (the host records the stream as failed unless the
    /// reader dropped it first).
    pub fn script_stream(self, messages: Vec<StreamMsg>) -> Self {
        self.lock().streams.push_back(Ok(messages));
        self
    }

    /// Script the next `execute_stream` to fail before any stream exists (the outer `Err`).
    pub fn script_stream_error(self, error: SandboxError) -> Self {
        self.lock().streams.push_back(Err(error));
        self
    }

    /// Script the next `execute_many` reply, in input order: one item per command.
    pub fn script_many(self, results: Vec<SandboxResult<ExecResult>>) -> Self {
        self.lock().many.push_back(results);
        self
    }

    /// Script the next state a `poll`/`wait` reports (applied to the task it is asked about).
    pub fn script_task_state(self, state: TaskState) -> Self {
        self.lock().task_states.push_back(state);
        self
    }

    /// Every call this mock has received, in order.
    pub fn calls(&self) -> Vec<MockCall> {
        self.lock().calls.clone()
    }

    /// How many times `cancel_session` was called.
    pub fn cancelled_sessions(&self) -> usize {
        self.lock().cancelled_sessions
    }

    /// Every task handle this mock created, in creation order, with current states.
    pub fn tasks(&self) -> Vec<Task> {
        self.lock().tasks.clone()
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, MockState> {
        self.inner
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }
}

impl Default for MockSandbox {
    fn default() -> Self {
        Self::new()
    }
}

/// The deterministic answer for a command no result was scripted for.
fn mock_exec_fallback(shell: &str) -> ExecResult {
    ExecResult {
        exit_code: 0,
        output: format!("mock: {shell}\n"),
        stopped_early: false,
        truncated: false,
    }
}

impl Sandbox for MockSandbox {
    fn execute(&self, shell: String, timeout_s: u32) -> BoxFuture<'_, SandboxResult<ExecResult>> {
        let result = {
            let mut state = self.lock();
            state.calls.push(MockCall::Execute {
                shell: shell.clone(),
                timeout_s,
            });
            state
                .exec
                .pop_front()
                .unwrap_or_else(|| mock_exec_fallback(&shell))
        };
        Box::pin(async move { Ok(result) })
    }

    fn execute_until(
        &self,
        shell: String,
        timeout_s: u32,
        stop_on: Vec<String>,
        hang_s: Option<u32>,
    ) -> BoxFuture<'_, SandboxResult<ExecResult>> {
        let result = {
            let mut state = self.lock();
            state.calls.push(MockCall::ExecuteUntil {
                shell: shell.clone(),
                timeout_s,
                stop_on,
                hang_s,
            });
            state
                .until
                .pop_front()
                .unwrap_or_else(|| mock_exec_fallback(&shell))
        };
        Box::pin(async move { Ok(result) })
    }

    fn execute_stream(
        &self,
        shell: String,
        timeout_s: u32,
        hang_s: Option<u32>,
    ) -> BoxFuture<'_, SandboxResult<CommandStream>> {
        let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
        let (cancel, _cancel_rx) = StreamCancel::new();
        let scripted = {
            let mut state = self.lock();
            state.calls.push(MockCall::ExecuteStream {
                shell: shell.clone(),
                timeout_s,
                hang_s,
            });
            state
                .streams
                .pop_front()
                .unwrap_or_else(|| Ok(vec![StreamMsg::Finished(mock_exec_fallback(&shell))]))
        };
        let outcome = match scripted {
            Ok(messages) => {
                for message in messages {
                    let _ = tx.send(message);
                }
                Ok(CommandStream::new(rx, cancel))
            }
            Err(error) => Err(error),
        };
        Box::pin(async move { outcome })
    }

    fn execute_many(
        &self,
        commands: Vec<Command>,
    ) -> BoxFuture<'_, Vec<SandboxResult<ExecResult>>> {
        let results = {
            let mut state = self.lock();
            state.calls.push(MockCall::ExecuteMany {
                commands: commands.clone(),
            });
            match state.many.pop_front() {
                Some(scripted) if scripted.len() == commands.len() => scripted,
                // A script with the wrong arity would break "one result per command"; fall
                // back deterministically instead of shortening the reply.
                _ => commands
                    .iter()
                    .map(|command| Ok(mock_exec_fallback(&command.shell)))
                    .collect(),
            }
        };
        Box::pin(async move { results })
    }

    fn spawn(&self, spec: SpawnSpec) -> BoxFuture<'_, SandboxResult<Task>> {
        let spawned = {
            let mut state = self.lock();
            state.calls.push(MockCall::Spawn { spec: spec.clone() });
            match spec.validate() {
                Err(error) => Err(error),
                Ok(()) => {
                    state.next_task_id = state.next_task_id.saturating_add(1);
                    let id = state.next_task_id;
                    let task = Task {
                        id,
                        kind: spec.kind,
                        state: TaskState::Running,
                        at: format!("mock:tasks/{id}.out"),
                    };
                    state.tasks.push(task.clone());
                    Ok(task)
                }
            }
        };
        Box::pin(async move { spawned })
    }

    fn poll(&self, id: u32) -> BoxFuture<'_, SandboxResult<TaskState>> {
        let outcome = {
            let mut state = self.lock();
            state.calls.push(MockCall::Poll { id });
            let scripted = state.task_states.pop_front();
            match state.tasks.iter_mut().find(|task| task.id == id) {
                Some(task) => {
                    if let Some(next) = scripted {
                        task.state = next;
                    }
                    Ok(task.state.clone())
                }
                None => Err(mock_not_found(id)),
            }
        };
        Box::pin(async move { outcome })
    }

    fn wait(&self, id: u32, timeout_s: u32) -> BoxFuture<'_, SandboxResult<TaskState>> {
        let outcome = {
            let mut state = self.lock();
            state.calls.push(MockCall::Wait { id, timeout_s });
            let scripted = state.task_states.pop_front();
            match state.tasks.iter_mut().find(|task| task.id == id) {
                Some(task) => {
                    if let Some(next) = scripted {
                        task.state = next;
                    }
                    // Contract: a wait that reaches its own timeout answers `Running`; this
                    // mock has no clock, so it answers the current state and never errors.
                    Ok(task.state.clone())
                }
                None => Err(mock_not_found(id)),
            }
        };
        Box::pin(async move { outcome })
    }

    fn cancel(&self, id: u32) -> BoxFuture<'_, SandboxResult<TaskState>> {
        let outcome = {
            let mut state = self.lock();
            state.calls.push(MockCall::Cancel { id });
            match state.tasks.iter_mut().find(|task| task.id == id) {
                Some(task) => {
                    task.state = TaskState::Cancelled;
                    Ok(TaskState::Cancelled)
                }
                None => Err(mock_not_found(id)),
            }
        };
        Box::pin(async move { outcome })
    }

    fn all(&self) -> BoxFuture<'_, SandboxResult<Vec<Task>>> {
        let tasks = {
            let mut state = self.lock();
            state.calls.push(MockCall::All);
            state.tasks.clone()
        };
        Box::pin(async move { Ok(tasks) })
    }

    fn cancel_session(&self) -> BoxFuture<'_, SandboxResult<usize>> {
        let stopped = {
            let mut state = self.lock();
            state.calls.push(MockCall::CancelSession);
            state.cancelled_sessions += 1;
            let mut stopped = 0usize;
            for task in &mut state.tasks {
                if matches!(task.state, TaskState::Running) {
                    task.state = TaskState::Cancelled;
                    stopped += 1;
                }
            }
            stopped
        };
        Box::pin(async move { Ok(stopped) })
    }

    fn ping(&self) -> BoxFuture<'_, SandboxResult<ServerInfo>> {
        let info = {
            let mut state = self.lock();
            state.calls.push(MockCall::Ping);
            ServerInfo {
                version: protocol::VERSION,
                transport: "mock".to_string(),
                session: None,
                uptime_ms: 0,
            }
        };
        Box::pin(async move { Ok(info) })
    }

    fn label(&self) -> &'static str {
        self.label
    }

    fn capabilities(&self) -> SandboxCapabilities {
        self.capabilities.clone()
    }
}

fn mock_not_found(id: u32) -> SandboxError {
    SandboxError::Wire(protocol::WireError::not_found(format!("no task {id}")))
}

/// A provider that hands out fresh [`MockSandbox`]es, one per [`SandboxProvider::open`].
///
/// This is the provider-level conformance mock: it records every session it opened so a test
/// can script or inspect them after the host has used them.
#[derive(Debug)]
pub struct MockProvider {
    label: &'static str,
    capabilities: SandboxCapabilities,
    opened: Mutex<Vec<Arc<MockSandbox>>>,
}

impl MockProvider {
    /// Label `"mock"`, conservative capabilities.
    pub fn new() -> Self {
        Self::with_label("mock")
    }

    /// A provider with a custom label.
    pub fn with_label(label: &'static str) -> Self {
        Self {
            label,
            capabilities: SandboxCapabilities::conservative(),
            opened: Mutex::new(Vec::new()),
        }
    }

    /// Declare the capabilities both the provider and the sessions it opens report.
    pub fn with_capabilities(mut self, capabilities: SandboxCapabilities) -> Self {
        self.capabilities = capabilities;
        self
    }

    /// Every session this provider opened, in order.
    pub fn opened(&self) -> Vec<Arc<MockSandbox>> {
        self.opened
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .clone()
    }
}

impl Default for MockProvider {
    fn default() -> Self {
        Self::new()
    }
}

impl SandboxProvider for MockProvider {
    fn label(&self) -> &'static str {
        self.label
    }

    fn capabilities(&self) -> SandboxCapabilities {
        self.capabilities.clone()
    }

    fn open(&self) -> BoxFuture<'_, SandboxResult<SandboxSession>> {
        let sandbox = Arc::new(MockSandbox::with_capabilities(self.capabilities.clone()));
        self.opened
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .push(Arc::clone(&sandbox));
        Box::pin(async move {
            let session: SandboxSession = sandbox;
            Ok(session)
        })
    }
}

// ---------------------------------------------------------------------------
// LocalSandbox — the behaviour-preserving backend
// ---------------------------------------------------------------------------

/// The in-process backend: commands run where `limes` runs, exactly as today.
///
/// The `Sandbox` impl lives in `agent_host.rs`, where `run_shell` / `run_shell_watch` /
/// `Inflight` are private; this type carries only what a backend needs to know: the session
/// workdir, the session directory (a command sees it as `$LIMES_SESSION_DIR`), and the
/// registry of live process groups so a stop aimed at the host still finds the commands.
///
/// Background work (`work.spawn`/`poll`/`wait`/`cancel`/`all`) is
/// [`SandboxError::Unsupported`] here: it is routed above the trait (the in-process task
/// table for agent tasks and every task in local mode; shell tasks go to a provider's
/// [`Sandbox::spawn`] when one is configured), so this backend only ever runs foreground
/// commands. `work.execute*` is wired and behaviour-identical to the calls it
/// replaces, including the output markers
/// (`[stopped early: …]`, `[killed after … timeout]`, `[stopped by the human]`) the guest
/// renders into the transcript, and the `truncated` bit the exec record keeps.
#[derive(Debug, Clone)]
pub struct LocalSandbox {
    workdir: PathBuf,
    session: PathBuf,
    /// Process groups this session started, shared with the host that owns the session. The
    /// registry clones over shared state, so a stop aimed at `HostState` reaches a command a
    /// backend started.
    inflight: crate::agent_host::Inflight,
}

impl LocalSandbox {
    /// Bind to one session. Both paths must exist by the time commands run; the session layout
    /// already owns creating them. Callers that also coordinate stops use
    /// [`LocalSandbox::with_inflight`].
    pub fn new(workdir: impl Into<PathBuf>, session: impl Into<PathBuf>) -> Self {
        Self::with_inflight(workdir, session, crate::agent_host::Inflight::new())
    }

    /// Bind to a session and to the host's live process-group registry.
    pub fn with_inflight(
        workdir: impl Into<PathBuf>,
        session: impl Into<PathBuf>,
        inflight: crate::agent_host::Inflight,
    ) -> Self {
        Self {
            workdir: workdir.into(),
            session: session.into(),
            inflight,
        }
    }

    pub fn workdir(&self) -> &Path {
        &self.workdir
    }

    pub fn session(&self) -> &Path {
        &self.session
    }

    pub fn inflight(&self) -> &crate::agent_host::Inflight {
        &self.inflight
    }
}

// ---------------------------------------------------------------------------
// Shared coded-error vocabulary (not a wire format)
// ---------------------------------------------------------------------------

/// The coded-error vocabulary and revision that sandbox backends share.
///
/// This is **not** a protocol implementation: the v1 NDJSON framing, request/response
/// envelopes and the `UdsSandbox` client that used to live here were removed together with
/// the `sandboxd` backend. What remains is the small vocabulary the host and provider
/// clients (OpenSandbox, the conformance mocks) use to classify failures, plus the
/// `VERSION` a backend reports from `Sandbox::ping`.
///
/// The WIT contract only has `result<_, string>`, so `WireError` keeps a branchable code
/// internally and the host flattens it with `SandboxError::to_wit_string`
/// (`"not-found: ..."`). A backend that does not need a code can use the plain
/// `SandboxError` variants; the coded form is kept because the provider clients classify
/// HTTP/execd failures with it.
pub mod protocol {
    /// The revision of the sandbox backend contract this host speaks. `Sandbox::ping`
    /// reports it; bump only with a backend-visible contract change.
    pub const VERSION: u16 = 1;

    /// A stable failure classification a backend can report.
    ///
    /// Codes are internal vocabulary, not a wire format; the guest only ever sees the
    /// flattened `"<label>: <message>"` string.
    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    #[repr(u8)]
    pub enum ErrorCode {
        /// Malformed request (missing or ill-typed field).
        BadRequest = 1,
        /// A state or contract violation between host and backend.
        Protocol = 2,
        /// No such task id.
        NotFound = 3,
        /// Version skew between host and backend.
        Version = 4,
        /// The backend/transport is gone, or the operation needs a backend that is not there.
        Unavailable = 5,
        /// Failure inside the backend (spawn failed, log file unwritable).
        Internal = 6,
        /// The backend cannot express this operation at all; do not retry it.
        Unsupported = 7,
    }

    impl ErrorCode {
        /// A stable, lowercase label; this is what gets flattened into the WIT error string.
        pub fn label(self) -> &'static str {
            match self {
                Self::BadRequest => "bad-request",
                Self::Protocol => "protocol",
                Self::NotFound => "not-found",
                Self::Version => "version-mismatch",
                Self::Unavailable => "unavailable",
                Self::Internal => "internal",
                Self::Unsupported => "unsupported",
            }
        }
    }

    /// A coded backend failure: a classification both ends can branch on and a message for
    /// the transcript.
    #[derive(Debug, Clone, PartialEq, Eq)]
    pub struct WireError {
        pub code: ErrorCode,
        pub message: String,
    }

    impl WireError {
        pub fn new(code: ErrorCode, message: impl Into<String>) -> Self {
            Self {
                code,
                message: message.into(),
            }
        }

        pub fn protocol(message: impl Into<String>) -> Self {
            Self::new(ErrorCode::Protocol, message)
        }

        pub fn not_found(message: impl Into<String>) -> Self {
            Self::new(ErrorCode::NotFound, message)
        }

        pub fn internal(message: impl Into<String>) -> Self {
            Self::new(ErrorCode::Internal, message)
        }
    }

    impl std::fmt::Display for WireError {
        fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            write!(f, "{}: {}", self.code.label(), self.message)
        }
    }

    impl std::error::Error for WireError {}
}

#[cfg(test)]
mod tests {
    use super::protocol;
    use super::{
        Command, ExecResult, Isolation, LocalSandbox, MockCall, MockProvider, MockSandbox, Sandbox,
        SandboxCapabilities, SandboxError, SandboxProvider, SandboxSession, SpawnSpec, StreamMsg,
        TaskKind, TaskState, MAX_OUTPUT_BYTES,
    };
    use std::sync::Arc;

    fn exec_result(exit_code: u32, output: &str, stopped_early: bool) -> ExecResult {
        ExecResult {
            exit_code,
            output: output.to_string(),
            stopped_early,
            truncated: false,
        }
    }

    #[test]
    fn spawn_spec_validation_mirrors_wit_invariants() {
        assert!(SpawnSpec::shell("ls", 5).validate().is_ok());
        assert!(SpawnSpec::agent("do it", "plan", None).validate().is_ok());
        let mut spec = SpawnSpec::shell("ls", 5);
        spec.harness = Some("plan".to_string());
        assert!(spec.validate().is_err());
        let mut spec = SpawnSpec::agent("do it", "plan", None);
        spec.harness = None;
        assert!(spec.validate().is_err());
    }

    #[test]
    fn sandbox_trait_is_object_safe() {
        let _boxed: Box<dyn Sandbox> = Box::new(LocalSandbox::new("/work", "/state/session"));
        let _arc: std::sync::Arc<dyn Sandbox> =
            std::sync::Arc::new(LocalSandbox::new("/work", "/state/session"));
    }

    #[test]
    fn backend_labels_match_the_doctor_vocabulary() {
        assert_eq!(LocalSandbox::new("/work", "/state").label(), "local");
        assert_eq!(LocalSandbox::new("/work", "/state").describe(), "local");
        let mock = MockSandbox::new();
        assert_eq!(mock.label(), "mock");
        assert_eq!(mock.describe(), "mock");
    }

    // -- capabilities ---------------------------------------------------------

    #[test]
    fn capabilities_default_is_conservative() {
        let default = SandboxCapabilities::default();
        assert_eq!(default, SandboxCapabilities::conservative());
        assert!(!default.supports_streaming);
        assert!(!default.supports_kill_group);
        assert!(!default.supports_persistent_fs);
        assert!(!default.supports_volume);
        assert!(!default.supports_background_tasks);
        assert!(!default.supports_warm_pool);
        assert_eq!(default.isolation, Isolation::Unknown);
        assert_eq!(default.max_timeout_s, None);
        assert_eq!(default.max_output_bytes, None);
        assert_eq!(Isolation::default(), Isolation::Unknown);
        assert_eq!(Isolation::Gvisor.label(), "gvisor");
    }

    #[test]
    fn capabilities_are_a_provided_trait_method() {
        // A backend does not have to implement `capabilities()` to compile: it inherits the
        // conservative default. One that does override it reports the deployment's truth.
        let local = LocalSandbox::new("/work", "/state/session");
        assert_eq!(local.capabilities(), SandboxCapabilities::conservative());

        let declared = SandboxCapabilities::conservative()
            .with_isolation(Isolation::Container)
            .with_max_output(MAX_OUTPUT_BYTES);
        let mock = MockSandbox::with_capabilities(declared.clone());
        assert_eq!(mock.capabilities(), declared);
        assert_eq!(mock.label(), "mock");
    }

    #[test]
    fn capabilities_builders_keep_the_conservative_base() {
        let caps = SandboxCapabilities::conservative()
            .with_isolation(Isolation::Kata)
            .with_max_output(4096);
        assert_eq!(caps.isolation, Isolation::Kata);
        assert_eq!(caps.max_output_bytes, Some(4096));
        assert!(!caps.supports_streaming);

        let local = SandboxCapabilities::local();
        assert!(local.supports_streaming);
        assert!(local.supports_kill_group);
        assert!(local.supports_persistent_fs);
        assert!(!local.supports_background_tasks);
        assert_eq!(local.max_output_bytes, Some(MAX_OUTPUT_BYTES));
    }

    // -- MockSandbox ----------------------------------------------------------

    #[tokio::test]
    async fn mock_exec_is_scripted_then_deterministic() {
        let mock = MockSandbox::new()
            .script_exec(exec_result(7, "scripted", true))
            .script_until(exec_result(0, "READY", true));
        let scripted = mock
            .execute("echo a".to_string(), 5)
            .await
            .expect("scripted exec");
        assert_eq!(scripted.exit_code, 7);
        assert_eq!(scripted.output, "scripted");
        assert!(scripted.stopped_early);
        assert!(!scripted.truncated);

        let fallback = mock
            .execute("echo b".to_string(), 5)
            .await
            .expect("fallback exec");
        assert_eq!(fallback.exit_code, 0);
        assert_eq!(fallback.output, "mock: echo b\n");
        assert!(!fallback.stopped_early);

        let until = mock
            .execute_until(
                "wait".to_string(),
                5,
                vec!["NEVER".to_string(), "READY".to_string()],
                Some(2),
            )
            .await
            .expect("scripted until");
        assert_eq!(until.output, "READY");
        assert!(until.stopped_early);

        let calls = mock.calls();
        assert_eq!(calls.len(), 3);
        assert!(matches!(calls[0], MockCall::Execute { .. }));
        assert!(matches!(
            &calls[2],
            MockCall::ExecuteUntil { stop_on, hang_s, .. }
                if stop_on == &["NEVER".to_string(), "READY".to_string()]
                    && *hang_s == Some(2)
        ));
    }

    #[tokio::test]
    async fn mock_stream_is_scripted_in_order_then_deterministic() {
        let mock = MockSandbox::new()
            .script_stream(vec![
                StreamMsg::Chunk("one\n".to_string()),
                StreamMsg::Chunk("two\n".to_string()),
                StreamMsg::Finished(exec_result(0, "one\ntwo\n", false)),
            ])
            .script_stream_error(SandboxError::Unavailable("gone".to_string()));

        let mut stream = mock
            .execute_stream("echo hi".to_string(), 5, Some(3))
            .await
            .expect("scripted stream");
        let mut seen = Vec::new();
        while let Some(message) = stream.recv().await {
            seen.push(message);
        }
        assert_eq!(seen.len(), 3);
        assert!(matches!(&seen[0], StreamMsg::Chunk(text) if text == "one\n"));
        assert!(matches!(&seen[1], StreamMsg::Chunk(text) if text == "two\n"));
        assert!(matches!(&seen[2], StreamMsg::Finished(result) if result.output == "one\ntwo\n"));

        let error = mock
            .execute_stream("bad".to_string(), 5, None)
            .await
            .err()
            .expect("scripted start failure");
        assert!(matches!(error, SandboxError::Unavailable(_)));

        // An exhausted script still yields a deterministic finished result.
        let fallback = MockSandbox::new();
        let mut stream = fallback
            .execute_stream("echo fallback".to_string(), 5, None)
            .await
            .expect("fallback stream");
        let mut messages = Vec::new();
        while let Some(message) = stream.recv().await {
            messages.push(message);
        }
        assert_eq!(messages.len(), 1);
        assert!(matches!(
            &messages[0],
            StreamMsg::Finished(result) if result.output == "mock: echo fallback\n"
        ));

        let calls = mock.calls();
        assert_eq!(calls.len(), 2);
        assert!(matches!(
            &calls[0],
            MockCall::ExecuteStream { shell, timeout_s, hang_s }
                if shell == "echo hi" && *timeout_s == 5 && *hang_s == Some(3)
        ));
        assert!(matches!(&calls[1], MockCall::ExecuteStream { shell, .. } if shell == "bad"));
    }

    #[tokio::test]
    async fn mock_many_preserves_input_order_and_independent_errors() {
        let mock = MockSandbox::new().script_many(vec![
            Ok(exec_result(0, "first", false)),
            Err(SandboxError::Unsupported("nope".to_string())),
            Ok(exec_result(3, "third", false)),
        ]);
        let commands = vec![
            Command::new("one", 1),
            Command::new("two", 1),
            Command::new("three", 1),
        ];
        let results = mock.execute_many(commands.clone()).await;
        assert_eq!(results.len(), 3);
        assert_eq!(results[0].as_ref().unwrap().output, "first");
        assert!(matches!(results[1], Err(SandboxError::Unsupported(_))));
        assert_eq!(results[2].as_ref().unwrap().output, "third");
        match &mock.calls()[0] {
            MockCall::ExecuteMany { commands: seen } => assert_eq!(seen, &commands),
            other => panic!("unexpected call {other:?}"),
        }

        // A scripted reply with the wrong arity is not accepted: the mock falls back so the
        // "one result per command" contract still holds.
        let fallback = MockSandbox::new().script_many(vec![Ok(exec_result(0, "only", false))]);
        let results = fallback.execute_many(commands).await;
        assert_eq!(results.len(), 3);
        assert_eq!(results[0].as_ref().unwrap().output, "mock: one\n");
        assert_eq!(results[2].as_ref().unwrap().output, "mock: three\n");
    }

    #[tokio::test]
    async fn mock_task_lifecycle_is_scripted_and_ordered() {
        let mock = MockSandbox::new()
            .script_task_state(TaskState::Done {
                exit_code: Some(0),
                output: "mock:tasks/1.out".to_string(),
            })
            .script_task_state(TaskState::Running);
        let task = mock
            .spawn(SpawnSpec::shell("sleep 1", 30))
            .await
            .expect("spawn");
        assert_eq!(task.id, 1);
        assert_eq!(task.kind, TaskKind::Shell);
        assert_eq!(task.state, TaskState::Running);
        assert_eq!(task.at, "mock:tasks/1.out");

        let done = mock.poll(1).await.expect("poll");
        assert!(matches!(
            done,
            TaskState::Done {
                exit_code: Some(0),
                ..
            }
        ));
        let still_running = mock.wait(1, 5).await.expect("wait");
        assert_eq!(still_running, TaskState::Running);

        // Exhausted script: wait/poll answer the current state, never an error.
        assert_eq!(mock.wait(1, 5).await.expect("wait"), TaskState::Running);

        let cancelled = mock.cancel(1).await.expect("cancel");
        assert_eq!(cancelled, TaskState::Cancelled);
        let all = mock.all().await.expect("all");
        assert_eq!(all.len(), 1);
        assert_eq!(all[0].state, TaskState::Cancelled);

        let error = mock.poll(99).await.expect_err("unknown id");
        assert!(matches!(error, SandboxError::Wire(_)), "{error:?}");
        assert!(error.to_wit_string().contains("not-found"), "{error}");
    }

    #[tokio::test]
    async fn mock_spawn_validates_the_wit_invariants() {
        let mock = MockSandbox::new();
        let mut bad = SpawnSpec::shell("ls", 5);
        bad.harness = Some("plan".to_string());
        let error = mock
            .spawn(bad)
            .await
            .expect_err("shell task with a harness");
        assert!(matches!(error, SandboxError::Unsupported(_)), "{error:?}");

        let mut agent = SpawnSpec::agent("summarise", "plan", None);
        agent.harness = None;
        let error = mock
            .spawn(agent)
            .await
            .expect_err("agent without a harness");
        assert!(matches!(error, SandboxError::Unsupported(_)), "{error:?}");
        assert!(mock.tasks().is_empty(), "a refused spawn allocates no id");
    }

    #[tokio::test]
    async fn mock_cancel_session_stops_every_running_task_once() {
        let mock = MockSandbox::new()
            .script_task_state(TaskState::Done {
                exit_code: Some(0),
                output: "done".to_string(),
            })
            .script_task_state(TaskState::Running)
            .script_task_state(TaskState::Running);
        let first = mock.spawn(SpawnSpec::shell("a", 5)).await.expect("spawn");
        let second = mock.spawn(SpawnSpec::shell("b", 5)).await.expect("spawn");
        assert_eq!((first.id, second.id), (1, 2));
        // Complete the first task, leave the second running.
        mock.poll(1).await.expect("poll");

        assert_eq!(mock.cancel_session().await.expect("cancel_session"), 1);
        assert_eq!(mock.cancelled_sessions(), 1);
        assert_eq!(mock.cancel_session().await.expect("second cancel"), 0);
        assert_eq!(mock.cancelled_sessions(), 2);
        let all = mock.all().await.expect("all");
        // A task that already finished is not retroactively "cancelled".
        assert_eq!(
            all[0].state,
            TaskState::Done {
                exit_code: Some(0),
                output: "done".to_string()
            }
        );
        assert_eq!(all[1].state, TaskState::Cancelled);
    }

    #[tokio::test]
    async fn mock_ping_and_label_are_deterministic() {
        let mock = MockSandbox::new();
        let info = mock.ping().await.expect("ping");
        assert_eq!(info.version, protocol::VERSION);
        assert_eq!(info.transport, "mock");
        assert_eq!(info.session, None);
        assert_eq!(info.uptime_ms, 0);
        assert_eq!(mock.label(), "mock");
        assert_eq!(mock.calls(), vec![MockCall::Ping]);

        let labelled = MockSandbox::with_label("fake-provider");
        assert_eq!(labelled.label(), "fake-provider");
        assert_eq!(labelled.describe(), "fake-provider");
    }

    // -- MockProvider ---------------------------------------------------------

    #[tokio::test]
    async fn mock_provider_opens_capability_tagged_sessions() {
        let caps = SandboxCapabilities {
            supports_streaming: true,
            supports_background_tasks: true,
            isolation: Isolation::Gvisor,
            ..SandboxCapabilities::conservative()
        };
        let provider = MockProvider::with_label("mock-provider").with_capabilities(caps.clone());
        assert_eq!(provider.label(), "mock-provider");
        assert_eq!(provider.describe(), "mock-provider");
        assert_eq!(provider.capabilities(), caps);

        let session: SandboxSession = provider.open().await.expect("open");
        assert_eq!(session.label(), "mock");
        assert_eq!(session.capabilities(), caps);
        assert_eq!(provider.opened().len(), 1);

        let concurrent: Arc<dyn Sandbox> = provider.open().await.expect("open again");
        assert_eq!(provider.opened().len(), 2);
        assert!(session.execute("a".to_string(), 1).await.is_ok());
        assert!(concurrent.execute("b".to_string(), 1).await.is_ok());

        // Sessions are independent: the first was never asked to cancel.
        let first = provider.opened();
        assert_eq!(first[0].cancelled_sessions(), 0);
        let _ = session.cancel_session().await;
        assert_eq!(first[0].cancelled_sessions(), 1);
        assert_eq!(first[1].cancelled_sessions(), 0);
    }

    #[tokio::test]
    async fn mock_sandbox_is_send_sync_and_arc_shareable() {
        // The trait requires Send + Sync; prove a shared mock can be driven concurrently.
        fn assert_send_sync<T: Send + Sync + ?Sized>() {}
        assert_send_sync::<MockSandbox>();
        assert_send_sync::<dyn Sandbox>();
        assert_send_sync::<dyn SandboxProvider>();

        let mock = Arc::new(MockSandbox::new());
        let first = {
            let mock = Arc::clone(&mock);
            tokio::spawn(async move { mock.execute("one".to_string(), 1).await })
        };
        let second = {
            let mock = Arc::clone(&mock);
            tokio::spawn(async move { mock.ping().await })
        };
        assert!(first.await.expect("join").is_ok());
        assert!(second.await.expect("join").is_ok());
        assert_eq!(mock.calls().len(), 2);
    }
}
