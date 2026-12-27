# limes/console/session

The MoonBit reader for a Limes session directory: used by the console API, the launcher and
the browser timeline. The Rust `limes-session` crate stays the terminal door's reader
(`limes sessions` / `show` / `watch` / `say`); both are **display readers** of one record and
are pinned to the same golden corpus (`tests/fixtures/sessions/`), so a change in one that the
other does not share fails `just check` ([ADR 0023](../../docs/adr/0023-two-readers-one-contract.md)).
The "Rust parity" section below is the mapping of each function to its Rust counterpart.

A session is a plain directory under `$LIMES_HOME/sessions/<id>`:

| path | what it is |
|---|---|
| `meta.json` | counters and status (host-written; every field optional on read) |
| `memory/transcript.json` | the model's working memory: `[{role, content}, ...]` |
| `transcript.json` | the pre-M2 name: a relative symlink to `memory/transcript.json` |
| `human/inbox.jsonl` | where a person writes; append-only, one message per line |
| `host.pid` | the running host's pid; `request_stop` signals it (SIGUSR1) |
| `log/tasks/index.jsonl` | append-only record of background tasks (one `start`/`end` line each) |
| `exec.jsonl` | the host's own record of what it ran, hash-chained by the host |
| `.lock` | held with `flock(2)` for the length of a run; `is_running` asks the kernel |
| `agents/<name>/exec.jsonl` | a sub-agent's exec record; shown with a `[<name>] ` prefix |

`memory/` is a directory because a deployment mounts it into the sandbox container (ADR 0009
§5): the host replaces the transcript with tmp+rename, so the mount is the directory, never
the file. `Session::transcript_path()` prefers `memory/transcript.json` and falls back to
`transcript.json` for a session no host has opened since the move; a symlinked transcript is
read through normally.

## Package layout

| file | what it holds |
|---|---|
| `meta.mbt` | `Meta`: tolerant `meta.json` load/parse/from_json, defaults, `is_running`/`is_terminal` |
| `session.mbt` | `Session`, `SessionInfo`, `Task`, `is_running`, human inbox resolution and append, `request_stop` |
| `timeline.mbt` | `Event`, `EventKind`, `SourceStamp`, transcript/exec/ledger events, `TimelineCache` |
| `util.mbt` | private helpers: paths, Rust-compatible trimming, strict JSON integers, UTF-8 byte compare, file stamps |
| `native.c` | the four native syscalls MoonBit core/x do not expose: `kill(pid,0)`+procfs liveness, SIGUSR1, `flock`, plus test-only hooks |
| `session_test.mbt` | blackbox contract tests mirroring `crates/session/tests/session.rs` |
| `session_wbtest.mbt` | whitebox tests: parsers/paths, held lock, symlink transcript, live SIGUSR1 stop |

Only MoonBit core + `moonbitlang/x/fs` (already in `console/moon.mod`) are used; there are
no new external dependencies. The package is native-only (the C helpers are Unix).

## Public API

Import `"limes/console/session"` (package `limes/console/session`).

### Constants and paths

```moonbit
pub const MEMORY_DIR : String = "memory"
pub const HUMAN_DIR : String = "human"
pub const HOST_PID_FILE : String = "host.pid"
pub fn default_home_base() -> String            // ~/.limes, else ".limes" (ignores LIMES_HOME)
pub fn default_home() -> String                 // $LIMES_HOME, else default_home_base()
pub fn human_inbox_path(session_dir : String) -> String
pub fn human_inbox_for(home : String, session : String) -> String
pub fn human_requests_path(home : String, session : String) -> String
pub fn find_human_request(home : String, session : String, request_id : String) -> Bool
pub fn record_human_request(home : String, session : String, request_id : String) -> Result[Unit, String]
```

### `Meta`

```moonbit
pub(all) struct Meta {
  session : String
  task : String
  turns : UInt64
  in_tokens : UInt64
  out_tokens : UInt64
  cached_tokens : UInt64
  cost_usd : Double
  status : String                 // "unknown" when absent
  started : String
  finished : String?
  summary : String?
  harness : String?
  component_sha256 : String?
}
pub impl Default for Meta
pub fn Meta::new() -> Meta                       // the defaults
pub fn Meta::load(dir : String) -> Meta          // never fails
pub fn Meta::parse(text : String) -> Meta        // never fails
pub fn Meta::from_json(value : @json.Json) -> Meta
pub fn Meta::is_running(self : Meta) -> Bool     // status == "running"
pub fn Meta::is_terminal(self : Meta) -> Bool    // done | failed | cancelled | interrupted
```

Missing, mistyped or malformed fields take their defaults; a missing/unreadable/invalid-UTF-8
`meta.json` yields the defaults, never an error.

### `Session`

```moonbit
pub struct Session { dir : String }             // cheap: open reads nothing; dir() is the accessor
pub fn Session::open(dir : String) -> Result[Session, String]   // fails only when not a dir
pub fn Session::dir(self : Session) -> String
pub fn Session::id(self : Session) -> String                    // meta.session, else dir name
pub fn Session::meta(self : Session) -> Meta
pub fn Session::transcript_path(self : Session) -> String
pub fn Session::ledger_path(self : Session) -> String
pub fn Session::exec_log_path(self : Session) -> String
pub fn Session::human_inbox_path(self : Session) -> String
pub fn Session::host_pid_path(self : Session) -> String
pub fn Session::is_running(self : Session) -> Bool
pub fn Session::tasks(self : Session) -> Array[Task]
pub fn Session::timeline(self : Session, since : Int?) -> Array[Event]
pub fn Session::source_stamp(self : Session) -> SourceStamp
pub fn Session::send_human(self : Session, line : String) -> Result[Unit, String]
pub fn Session::request_stop(self : Session) -> Result[Unit, String]
pub fn Session::list(home : String) -> Array[SessionInfo]
```

`stop_path()` is also provided (deprecated) only for source parity with the Rust crate's
kept-for-compilation method; there is no stop file, and writing one does nothing.

```moonbit
pub(all) struct SessionInfo { dir : String; meta : Meta; running : Bool }
pub fn SessionInfo::id(self : SessionInfo) -> String
pub fn SessionInfo::session(self : SessionInfo) -> Result[Session, String]
```

The top-level inbox doors (the console API and `limes say`):

```moonbit
pub fn send_human(home : String, session : String, text : String) -> Result[Unit, String]
pub fn send_human_at(human_dir : String, text : String) -> Result[Unit, String]
pub fn is_running(dir : String) -> Bool
```

`send_human` resolves the inbox exactly like the host: `LIMES_HUMAN_DIR` when set (absolute
as-is, relative joined onto the session directory), else `<home>/human/<session>/` when that
directory exists (the shape both launchers create), else `<session>/human/`. It appends
`text + "\n"` as given, with no trimming or blank check — the Rust
`limes_session::send_human`, used by the HTTP handler after `validate_message`.
`Session::send_human` is the person-facing method and does validate (trailing CR/LF is
stripped; an empty/whitespace-only line is refused). `send_human_at` is a MoonBit-only
helper for a launcher that has already resolved a shared-claim human directory: it creates
`human_dir` and appends `text + "\n"` to `<human_dir>/inbox.jsonl`.

### Timeline and tasks

```moonbit
#derive(Eq, Compare, Debug)
pub(all) enum EventKind { System; Model; Tool; Human; Status; Task; Done; Unknown }
pub fn EventKind::as_str(self : EventKind) -> String
pub impl Show for EventKind
pub extend EventKind with Show::{to_string}

pub(all) struct Event { seq : Int; kind : EventKind; detail : String; at : String? }

pub(all) struct SourceStamp {
  transcript_len : UInt64; transcript_mtime : UInt64
  ledger_len : UInt64; ledger_mtime : UInt64
  exec_len : UInt64; exec_mtime : UInt64
}

pub struct TimelineCache { /* stamp, cached_events */ }   // construct with new() / Default
pub fn TimelineCache::new() -> TimelineCache
pub impl Default for TimelineCache
pub fn TimelineCache::events(self : TimelineCache, session : Session) -> ArrayView[Event]
pub fn TimelineCache::since(self : TimelineCache, session : Session, since : Int?) -> Array[Event]
pub fn TimelineCache::invalidate(self : TimelineCache) -> Unit

pub(all) struct Task {
  id : UInt; kind : String; harness : String?; at : String; state : String; output : String?
}
```

## Semantics

- **Home**: `$LIMES_HOME` when set and non-empty, else `~/.limes` — `$HOME/.limes` on
  Unix, `%USERPROFILE%\.limes` on Windows — else the relative `.limes` when the home
  variable is unset or empty. `default_home_base()` is the `~/.limes` half without
  consulting `LIMES_HOME` (the fallback the console and host share). Empty variables count
  as unset; values are otherwise used verbatim (the console config layer trims its own
  variables, matching the historical Rust console (`crates/console`, since removed)).
- **Reading never fails.** A torn, missing, unreadable or mistyped file is an absence, not an
  error. Only `open` (not a directory), `send_human`/`request_stop` (writes/signals) and
  their helpers return `Err`.
- **Writing is append or signal.** `send_human` appends a line; `request_stop` sends SIGUSR1
  to the pid in `host.pid`. There is no stop file: a command that can write files must not be
  able to forge the person's brake. Nothing here rewrites the transcript.
- **Meta defaults**: `status` is `"unknown"` when absent; counters default to 0, `cost_usd` to
  0.0; optional strings to `None`; optional fields of the wrong JSON type are ignored.
- **List order**: newest `started` first, then session id ascending, byte-lexicographically
  (Rust `String::cmp`). `meta.started` is `"epoch:<secs>"` today, so this is a string order,
  not a numeric one; a session with `"epoch:90"` sorts before one with `"epoch:200"`.
  Directories without a readable `meta.json` or without a session id are skipped; a missing
  `sessions/` root is an empty list.
- **Transcript**: `memory/transcript.json` wins when both names exist; otherwise the legacy
  `transcript.json` (symlinks followed). A non-array or unparsable transcript is an empty
  event list. Only the read is tolerant: the transcript is the model's own memory.
- **Timeline order and `seq`**: transcript events in their order, then `exec.jsonl` events
  sorted by their recorded `ts` (session's own file first, then agents sorted by directory
  name; equal timestamps keep insertion order), then `log/tasks/index.jsonl` in its order.
  `seq` is the index in that merged list, assigned after merging and **absolute**: 
  `timeline(Some(last_seen))` returns the events with `seq > last_seen`, so pages compose.
  A later exec record can shift `seq` values; that is the Rust contract too.
- **Event details**: transcript content is shown as written, except a `user` message whose
  content starts (after whitespace) with `[human]` — the `[human]` prefix and the whitespace
  after it are stripped, and the kind is `human`. A `user` message starting with `[turn ` is
  `status`; any other `user` message is `tool`; `system` → `system`; `assistant` → `model`;
  any other role → `unknown`. Array content is flattened by joining `text` (or `content`)
  string blocks with `"\n"`; other JSON content is rendered as compact JSON (object keys
  sorted, like serde_json's BTreeMap). `at` is `Some("epoch:<secs>")` when a source records
  `ts`, else `None`.
- **Exec records**: line-oriented JSON; a torn line is skipped. Detail is
  `$ <shell> → exit <code>, <duration> ms` (exit is an integer literal, not a float; negative
  allowed; `duration_ms` defaults to 0), or `$ <shell> → started in the background` when
  `exit` is absent/null/mistyped, with `, stopped early` appended when `stopped_early` is
  `true`. An agent's record is prefixed `[<agent-dir-name>] `.
- **Ledger events**: `start` → `<kind> task <id> started` (kind defaults to `"shell"`);
  `end` by state — `done` → `<kind> task <id> done` plus ` (exit <n>)` when an integer
  `exit` is present; `failed` → `... failed: <error>` (default `"unknown error"`);
  `cancelled` → `... cancelled`; any other state → `... <state>` as a `task` event. Lines
  without an unsigned integer `id` or without `event` are skipped.
- **Tasks**: `start` lines create rows; `end` lines update the first row with the same id
  (state defaults to `"done"`, output from `output`), or create a row if there was no start.
  `harness` and `kind` are kept from `start`, and from an end-only row when present.
- **Human inbox**: see the resolution rule above. `LIMES_HUMAN_DIR` is read on every call.
  `Session::send_human` trims trailing `\r`/`\n`, refuses a line that is empty or only
  Unicode whitespace, creates parent directories, and appends exactly one `\n`. The legacy
  `<session>/inbox.jsonl` is never written. The transcript is never touched.
- **Soft stop**: reads `host.pid`, trims it, parses a decimal `i32` (optional sign, no
  trailing junk, overflow rejected), rejects `<= 0`, verifies the pid is alive
  (`kill(pid, 0)`) and, when Linux procfs is available, that the basename of
  `/proc/<pid>/cmdline`'s argv[0] contains `limes` (so a reused pid is not signalled), then
  sends `SIGUSR1`. `Ok` means the signal was delivered.
  Error strings reproduce Rust's anyhow context chain exactly:
  - missing/unreadable `host.pid`: `no running host for this session (<path> is missing; only
    a live `limes run` publishes it): <io error>`, where the io error is
    `std::io::Error`'s text — `No such file or directory (os error 2)`, `Is a directory (os
    error 21)`, or `stream did not contain valid UTF-8`;
  - malformed pid: `<path> does not name a process id: <debug>: <ParseIntError>`, where
    `<debug>` is Rust's `{:?}` rendering of the trimmed text (quotes, backslashes,
    tab/newline/CR/NUL and other ASCII controls escaped, e.g. `"not-a-pid"` or
    `"a\"b"`), the trimmed text is parsed as Rust `i32` does with overflow checked digit by
    digit, and the suffix is Rust's `ParseIntError` Display (`invalid digit found in
    string`, `cannot parse integer from empty string`, `number too large to fit in target
    type`, `number too small to fit in target type`);
  - pid `<= 0`: `<path> names an invalid pid <pid>`; stale/dead/non-limes pid: `<path> names
    pid <pid>, which is not a running limes host; the file is stale` — both direct `anyhow!`
    errors with **no** inner suffix.
  Unix/Linux only; a Kubernetes Pod is a separate PID namespace and the console refuses soft
  stop for it before reaching this package.
- **Liveness lock**: `is_running(dir)` opens `<dir>/.lock` and tries
  `flock(LOCK_EX | LOCK_NB)`; success means the host is not holding it (idle) and is released
  immediately; failure means the host is live. A missing/unopenable `.lock` is not running.
  The lock file itself survives the run; the lock does not.
- **Cache**: `TimelineCache` keeps the last `(len, mtime_ms)` fingerprint for the transcript,
  ledger and exec record and re-parses only when one differs. `events` returns a view of the
  cached array; `since` filters the cached timeline; `invalidate` drops it.

## Rust parity: differences and gaps

These are deliberate, documented differences from `crates/session`:

1. **Errors are `Result[T, String]`**, not `anyhow::Error`, and the message text reproduces
   Rust's `anyhow` Display: the context string plus, for `.with_context` sites, `: <source>`
   with the exact underlying io/parse error (checked by exact-string tests for
   `request_stop`, including Rust's `{:?}` escaping in the malformed-pid context; only
   non-printable non-ASCII characters in corrupt content are kept verbatim instead of
   `\u{...}`-escaped). (The reader's infallible functions return values, as in Rust.)
2. **Native-only and Linux-specific helpers.** `host_is_live`/SIGUSR1/`flock` are in
   `native.c`; the package declares `supported_targets = "native"`. Without procfs the pid
   check falls back to plain liveness, as in Rust. There is no non-Unix implementation.
3. **`send_human_at` is an extra helper** (not in the Rust session crate; it corresponds to
   the launcher's `append_human`). Top-level `send_human` keeps the Rust crate's raw
   append without blank validation; `Session::send_human` is the validating method.
4. **`Event.seq` is `Int` (32-bit)**, Rust `usize`; timelines with more than 2^31 rows are
   out of scope. **`Task.id` is `UInt`** (the Rust `u32`; a u64 id is truncated to u32).
5. **`source_stamp` returns a `SourceStamp` struct** instead of a 6-tuple; same fields and
   order.
6. **`TimelineCache::events` returns `ArrayView[Event]`**, the MoonBit analogue of Rust's
   `&[Event]`.
7. **Exact JSON integer rules.** All parses here use `preserve_number_repr=true`, so
   `as_u64`/`as_i64` behave like serde_json: only integer literals count (`1.0` and `1e2` are
   floats and ignored for ids, timestamps, exits, counts), negative ids are ignored, and
   integer values larger than 2^53 are read exactly from the source digits. This holds for
   every parse the package does; only a `Json` value handed to `Meta::from_json` after being
   built by hand or parsed without the option falls back to accepting an integral Double.
8. **Non-string transcript content** is rendered as compact JSON with sorted object keys.
   Scalars are exact except that a number's original literal text is kept (e.g. `1e2` shows
   as `1e2` rather than serde_json's `100.0`); this is the fallback for content that is not
   a string or an array of text blocks, which guest transcripts do not produce today.
9. **String ordering** is byte-lexicographic via `compare_utf8` (matching Rust
   `String::cmp`) for `started`, session ids and agent directory names. Note that MoonBit's
   `Compare for String` is shortlex (shorter first) and must not be used here; the tests
   pin this. Non-BMP ordering is compared on UTF-8 bytes, so it matches Rust exactly.
10. **Home rule**: `default_home` / `default_home_base` port the updated
    `crates/session/src/lib.rs` (`$LIMES_HOME` filtered for non-empty, else
    `$HOME/.limes` / `%USERPROFILE%\.limes`, else `.limes`). The Windows branch is
    selected with `#cfg(platform="windows")` (the C helpers keep the package Unix-buildable);
    the tests run on Unix and pin the Unix rules.
11. **`Meta::new()`** is the explicit constructor for `Default::default()`; both exist.
12. **Test-only C hooks** in `native.c` (`limes_session_test_*`) exist for the whitebox
    tests (held lock, symlink, dummy `limes` and plain `sleep` hosts). They are not part of
    the public API and are never called by production code.

## Tests

```bash
moon test --target native console/session
```

`session_test.mbt` mirrors every integration test in `crates/session/tests/session.rs` and
adds: event-kind vocabulary/order, ledger phrasing edge cases, transcript shape fallbacks
(blocks, unknown roles, missing/non-string content, leading whitespace), top-level inbox
resolution (launched vs by-hand vs `LIMES_HUMAN_DIR`, raw append, `send_human_at`), exact
`request_stop` error strings (missing/unreadable `host.pid` with the io error suffix, every
`ParseIntError` suffix, Rust Debug escaping of the malformed text, invalid and stale pids
without a suffix), byte-lexicographic list
ordering, exec agent prefixes and stable timestamp ties, exact integer-literal JSON rules,
and source-stamp fingerprints.
`session_wbtest.mbt` covers the decimal/u64/i64 parsers, the Rust-Debug string renderer,
JSON integer extraction, path and
Unicode-trimming helpers, the held-`flock` state, a symlinked transcript, the live SIGUSR1
stop against a dummy `limes` process (including whitespace and a leading `+` in
`host.pid`), and refusal to signal a live non-limes process.
