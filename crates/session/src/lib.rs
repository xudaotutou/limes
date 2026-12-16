//! The shared reader for a Limes session directory.
//!
//! A session is a plain directory under `$LIMES_HOME/sessions/<id>`:
//!
//! ```text
//! <session>/
//!   meta.json                 counters and status (written by the host)
//!   memory/transcript.json    the model's working memory: [{role, content}, ...]
//!   transcript.json           the pre-M2 name, a relative symlink to memory/transcript.json
//!   inbox.jsonl               legacy human surface (pre-P0-2 sessions)
//!   human/inbox.jsonl         where a person writes; append-only, one message per line
//!   host.pid                  the running host's pid; SIGUSR1 stops the command in flight
//!   log/tasks/index.jsonl     append-only record of background tasks (start/end lines)
//! ```
//!
//! `memory/` is a directory, not the file, because a deployment mounts it into the sandbox
//! container (ADR 0009 §5): the host replaces the transcript with tmp+rename, and a
//! single-file bind mount would keep pointing at the replaced inode. The old
//! `<session>/transcript.json` name is kept as a symlink so a reader written before the move
//! (or a person with a `cat` command) still finds it. [`Session::transcript_path`] prefers
//! the canonical path and falls back to the legacy file for a session the host has not
//! touched since.
//!
//! The console API and the host's terminal commands (`limes watch`, `limes say`) both
//! need to read this, and the whole point of this crate is that they do it *once*. It has
//! no UI dependency — only `serde_json` and `anyhow` — so the console can depend on it
//! without dragging a terminal toolkit in.
//!
//! Two rules hold everywhere here:
//!
//! - **Reading never panics.** A torn or missing file is an absence, not a crash: a live
//!   session is being written to while this runs.
//! - **Writing is append or signal.** [`Session::send_human`] appends to the human inbox and
//!   [`Session::request_stop`] sends SIGUSR1 to the host named by `host.pid` (there is no
//!   stop file: a command that can write files must not be able to forge the person's
//!   brake). Nothing here ever rewrites the transcript: that file is the model's own memory,
//!   and the model is invited to rewrite it itself.
//!
//! What it does *not* do: launch sessions (that is the console's launcher or the CLI),
//! hold locks on a session, or decide anything from what it reads. The transcript and
//! `meta.json` are untrusted, model-influenced data; treating them as evidence is the
//! console's decision to get wrong, not this crate's job to make.

pub mod meta;
pub mod session;
pub mod timeline;

pub use meta::Meta;
pub use session::{human_inbox_for, send_human, Session, SessionInfo, Task, HOST_PID_FILE};
pub use timeline::{Event, EventKind, TimelineCache};

/// The subdirectory of a session that holds the model's memory.
///
/// The same name the host uses (`MEMORY_DIR` in `crates/host/src/agent_host.rs`). It is the
/// unit a deployment mounts into the sandbox: `session_memory:/state/sessions/<id>/memory`
/// on Compose, a `memory` volume on both Pods on K3s (ADR 0009 §5).
pub const MEMORY_DIR: &str = "memory";

/// The subdirectory of a session that holds the human's write surface.
pub const HUMAN_DIR: &str = "human";

/// The user's home directory: `HOME` on Unix, `USERPROFILE` on Windows.
fn user_home_dir() -> Option<std::path::PathBuf> {
    #[cfg(windows)]
    let value = std::env::var_os("USERPROFILE");
    #[cfg(not(windows))]
    let value = std::env::var_os("HOME");
    value.filter(|value| !value.is_empty()).map(std::path::PathBuf::from)
}

/// `~/.limes` (`%USERPROFILE%\.limes` on Windows), ignoring `LIMES_HOME`.
///
/// This is the fallback the console and host share when neither a fixture nor an
/// explicit `LIMES_HOME` names another directory.
pub fn default_home_base() -> std::path::PathBuf {
    user_home_dir()
        .map(|home| home.join(".limes"))
        .unwrap_or_else(|| std::path::PathBuf::from(".limes"))
}

/// `$LIMES_HOME`, defaulting to `~/.limes` (`%USERPROFILE%\.limes` on Windows) —
/// the same rule the host, the console and the CLI use.
pub fn default_home() -> std::path::PathBuf {
    std::env::var_os("LIMES_HOME")
        .filter(|value| !value.is_empty())
        .map(std::path::PathBuf::from)
        .unwrap_or_else(default_home_base)
}
