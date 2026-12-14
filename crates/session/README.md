# limes-session

The shared reader for a Limes session directory, used by the console API and the host's
terminal commands `limes watch` and `limes say` (and available to any future CLI). No UI
dependency: only `serde_json` and `anyhow`, so the console can read sessions without dragging
a terminal toolkit in.

A session is a plain directory under `$LIMES_HOME/sessions/<id>`:

| path | what it is |
|---|---|
| `meta.json` | counters and status (host-written; every field optional on read) |
| `memory/transcript.json` | the model's working memory: `[{role, content}, ...]` |
| `transcript.json` | the pre-M2 name: a relative symlink to `memory/transcript.json`, kept for older readers |
| `human/inbox.jsonl` | where a person writes; append-only, one message per line |
| `host.pid` | the running host's pid; `request_stop` signals it (SIGUSR1) to stop the command in flight |
| `log/tasks/index.jsonl` | append-only record of background tasks (one `start`/`end` line each) |

`memory/` is a directory because a deployment mounts it into the sandbox container (ADR 0009
§5): the host replaces the transcript with tmp+rename, so the mount is the directory, never
the file. `Session::transcript_path()` prefers `memory/transcript.json` and falls back to
`transcript.json` for a session no host has opened since the move; a transcript that is a
symlink is read through normally.

## API

```rust
use limes_session::Session;

let sessions = Session::list(&home);            // newest first; non-sessions skipped
let session = Session::open(&dir)?;             // a directory, nothing read yet
let meta = session.meta();                      // defaults for missing fields, never panics
let events = session.timeline(None);            // transcript + task ledger, in order
let page = session.timeline(Some(last_seq));    // only events with seq > last_seq
session.send_human("please run the tests")?;    // appends to human/inbox.jsonl
session.request_stop()?;                        // SIGUSR1 -> the pid in host.pid

// The same thing addressed from outside a session, which is what the console API and
// `limes say` use: the channel resolution (LIMES_HUMAN_DIR, else <home>/human/<id>/ for a
// launched session, else <session>/human/) lives in one place.
limes_session::send_human(&home, "night-1", "use make -j4")?;
```

`TimelineCache` wraps the same timeline with the `(len, mtime)` fingerprint the console and
`limes watch` poll with, so a poller does not re-parse an unchanged transcript.

## The two rules

- **Reading never panics.** A torn, missing or mistyped file is an absence, not a crash: a
  live session is being written while this runs.
- **Writing is append or signal.** `send_human` appends a line; `request_stop` sends SIGUSR1
  to the host named by `<session>/host.pid`. There is no stop file: a command runs with the
  same uid and can write files in the session directory, so a writable `stop` let it forge the
  person's brake. Nothing here rewrites the transcript: that file is the model's own memory.

## Soft stop

`request_stop()` reads `<session>/host.pid`, refuses a file that is missing, not a pid, a dead
pid, or a live pid whose `/proc/<pid>/cmdline` is not a limes process (best effort: pid reuse
must not aim the brake at an unrelated process), and returns `Ok(())` only when
`kill(pid, SIGUSR1)` was delivered. The host counts the signal and ends the command in flight,
so the run continues with exit 130; it does not kill the session. Unix only.

The residual is a namespace: the process calling `request_stop` must be able to signal the
host, so the console and the host have to share a PID namespace (true when they run in the
same container or Pod, as `deploy/` does). A Kubernetes Pod is a separate namespace, so the
console refuses soft stop for a Pod and points at `DELETE /api/sessions/{id}` instead.

## Timeline order

`memory/transcript.json` and `log/tasks/index.jsonl` are independent append-only files with no
shared clock, so the merge is by source order: **the transcript in its own order first, then
the task ledger in its own order.** `Event::seq` is the index in that merged list, which is
what `since` pages on; it is absolute, so pages compose. `Event::at` carries a timestamp when
a source records one (neither does today).

## Tests

```bash
cargo test -p limes-session
```

The demo prints a real session's timeline:

```bash
cargo run -p limes-session --example timeline -- /path/to/.limes/sessions/<id>
```
