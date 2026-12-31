# Development

**On this page:** [Development loop](#development-loop) · [Language policy](#language-policy) ·
[MoonBit modules and tests](#moonbit-modules-and-tests) · [Console development](#console-development) ·
[Tool-loop development](#tool-loop-development) · [UI and CSS development](#ui-and-css-development) ·
[CI and release workflows](#ci-and-release-workflows) · [Layout](#layout) · [Licence](#licence)

## Development loop

Keep the loop local and cheap; CI is a gate, not a build farm. The console is a MoonBit module (`console/`) on
MoonBack 0.9.0: its inner loop is the MoonBit toolchain (`just moon-check`, `moon test console/server`,
`just console-check`, `just moon-console`), not a Cargo LTO relink.

Every entry point is a `just` recipe ([ADR 0022](adr/0022-moonbit-first-language-policy.md) §4): run
`just <recipe>`, never `sh path/to/script.sh`; `scripts/` and `tests/` are what a recipe calls, and `just --list`
is the surface. The one requirement is a POSIX `sh` on PATH while a recipe runs (Git Bash on Windows); a gate
*inside* an image has no `just` and calls its script directly. JS tests run locally under Bun (`just ui-test` and
`bun test tools/limes-launcher/test`); CI runs the launcher suite under `node --test` and the
jsdom wire test under Bun. The wire test uses **jsdom 26.1.0** (`npm install --prefix
/tmp/domtest jsdom@26.1.0`; jsdom 31's undici interceptors are not available under Bun yet). On Windows `just`
also resolves its Python helper scripts through `uv` (the default `PYTHON` is `uv run --no-project --python
3.12 python`, while Linux/macOS use `python3`).

```bash
just check        # build the components + every offline check (no key, no network; several minutes)
just kernel       # MoonBit -> core wasm -> the harness components + the kernel fixture
just host         # limes for local work (glibc, fast iteration)
just host-musl    # the static musl binary that ships
just gateway      # host/test gateway: dynamic glibc (MoonBit native; needs gcc + ar)
just gateway-musl # Alpine-image gateway: dynamic musl (needs a musl C toolchain)
just gateway-tls-test  # offline HTTPS loopback smoke against the host gateway
just bindings     # regenerate kernel/gen* after editing the WIT

just moon-console          # build the MoonBit console: build/console/limes-console (native)
just moon-console-musl     # the same, static Linux via scripts/mooncc (what the image copies)
just moon-console-smoke    # loopback smoke: fail-closed, port 0, auth, static, body, SIGTERM
just moon-console-golden   # 43-case contract harness against golden transcripts
just console-image         # console image: static MoonBit console + build/ui + kubectl
just console               # aliases: console = moon-console, console-musl = moon-console-musl
just console-check         # type-check all eight console packages (incl. console/repo, console/durable)
just console-test          # run all eight console packages' tests (incl. console/repo, console/durable)
just console-dev           # debug console binary for running by hand
just ui           # build the browser UI into build/ui (MoonBit -> one ES module)
just ui-check     # type-check the UI without building it
just mcp          # limes-mcp: the client the model runs for external tools
just forge        # limes-forge (MoonBit): build a MoonBit .mbtx into a signed-off tool artifact
just forge-static # the static forge binary copied into limes:code-moonbit
just toolhost     # limes-toolhost (Rust): the digest-verifying tool runner
just toolhost-musl # static limes-toolhost for the code-moonbit, toolhost and release images
just audit        # limes-audit: verify, summarize, seal a chained ledger

just image        # Alpine image: limes + gateway + mcp + audit + harness components
just image-toolbox  # manual only: the shipped image + jj 0.48.0, no git (~63 MB; needs `image`)
just image-toolhost # limes-toolhost:dev: static toolhost + moonrun, no compiler, no key
just image-code-moonbit # limes:code-moonbit: the builder image (MoonBit + forge + toolhost)
just smoke-model  # one task against a real endpoint; skips unless LIMES_API_KEY is set
```

Rust crates have test targets (`just session-test`, `just mcp-test`, `just audit-test`); suites use OS-picked
ports (`tests/ports.sh`). Console package tests run in `just moon-test`/`just console-test` (all eight console
packages, including `console/repo` and `console/durable`); the outer
43-case harness is `console/tests/` (`just moon-console-golden`, i.e. `console/tests/run.sh --golden`). CI and
release run the golden harness and `just moon-console-smoke` outside `just check`; `just console-image` builds from
`build/console/limes-console`, and `scripts/check-console-security.sh` is in `just check`.

`just host-agent "..."` runs one session against a real model (optional id and workdir:
`just host-agent "task" "session" "/path/to/workdir"`); `just run-hardened "..."` uses the two hardened containers.
Build output is under `build/` (see [Layout](#layout)), separate from `target/` and `_build/`.

## Language policy

**MoonBit is the default for a new process, library, adapter or component.** Rust needs one of the four exceptions
in [ADR 0022](adr/0022-moonbit-first-language-policy.md): the agent host (wasmtime + OS layer), a deliberately
independent second implementation (`limes-audit`), an existing sandbox CLI (`limes-mcp`), or the digest-verifying
tool runner (`limes-toolhost`); the commit says which, and existing Rust is not ported for its own sake.

The reason is the feedback loop and disk: on one Linux AMD64 machine on 2026-12-18, a one-file `crates/host` change
cost a **5m12s** release relink (LTO over wasmtime) with **11 GB** of `target/`; a one-file MoonBit change cost
**2m41s** for the native console or **1m42s** for the seven kernel components, with `_build/` at **816 MB**.
`just check` needs `target/release/limes` first, so the host relink is the common path; new MoonBit work keeps that
number from growing, and `just host`/Rust test targets stay unchanged.

## MoonBit modules and tests

The MoonBit side is six modules, each a `moon.mod` that picks its own backend with `preferred_target`, so a
per-module `moon` command takes no `--target` flag:

| module | `preferred_target` | what it is |
|---|---|---|
| `kernel/` | `wasm` | the kernel component |
| `gateway/` | `native` | the credential gateway, two dynamic artifacts (host glibc for tests, musl for the image; needs a C toolchain) |
| `ui/` | `js` | the browser bundle, one static ES module (needs bun for its tests) |
| `console/` | `native` | the control plane on MoonBack 0.9.0: executable + `setup`/`start`/`down`/`serve`, HTTP adapter, config/token authentication, person-managed provider/MCP/skill/secret/toolhost control plane, launcher (remaining main file store + runtime incl. managed local toolhost with durable state), session reader, repository layer (`console/repo`, incl. schema-v7 outbox read/mark use cases), durable read model + file adapters (`console/durable`: journal/checkpoint/transcript facts, retention sweep, usage-ledger read, outbox-backed derived MCP catalogs and tool active dirs, the full console secret store read/write/delete/health, and the tool artifact validation/store), the two-projection derived-projection outbox facts/reconciler (`console/server/outbox.mbt`; MCP catalogs and tool active dirs), and the package-level process-local `tool_active_lock` (`console/server/mcp_registry.mbt`) serializing active-dir mutations/syncs; `console/core` is off `console/db` and filesystem-free (domain records + audit/catalog/secret-read ports); the remaining main file store (`files.mbt`, `human_files.mbt`, `artifact_manifest.mbt`, `git.mbt`, `skills.mbt`) is still in `console/launcher` while `console/durable` is the target home for the remaining file-store work |
| `edge/` | `native` | optional external-protocol adapter: OpenAI/Anthropic via `moonmuse`, ACP via `moonacp`, A2A via `moona2a`, Agent Skills via `moonskill`; not part of the gateway TCB |
| `forge/` | `native` | the tool artifact builder: `moon build` a `.mbtx`, digest it, write `tool.manifest.json`; in the `limes:code-moonbit` builder image, never in the runtime image, never holds a credential (ADR 0022 §3, ADR 0029) |

The root `moon.work` names all six, so root `moon check`/`moon build`/`moon test` cover every module on its own
backend (`moon test` prints one `Total tests` line per backend) and write to single `_build/`.

The console packages are `console/src`, `console/server`, `console/core`, `console/launcher`, `console/session`,
`console/db`, `console/repo` and `console/durable` (`console/tests/` is the Python harness); only
`console/server` imports MoonBack, and `console/db` alone calls SQLite via `moonbit-community/sqlite3@0.2.5`
(SQLite 3.49.1; transitive `moonbitlang/async`, declared 0.22.7 and resolved 0.22.11), schema v1–v7 with
migrations and legacy import (v7 adds the ADR 0037 Phase 4a/4b outbox table/index). P1a/P1b helpers are in `console/launcher/` (`human_files.mbt`,
`artifact_manifest.mbt`, `git.mbt`); ADR 0035 added `console/db/registry.mbt` (providers, MCP servers, skills,
secret metadata, toolhost), `console/launcher/{secrets,skills,toolhost}.mbt`, `console/core` provider/MCP
control, and `console/server/registries.mbt` (wave 5 moves the secret store and tool artifacts to
`console/durable`, leaving `console/launcher/{skills,toolhost}.mbt`).
ADR 0037 (storage layers): Phase 1 moved core's DB/audit access
out (core owns `ProviderRecord`/`McpServerRecord`/`ActiveToolRecord` and a `ConsoleAuditSink` port;
`console/server/mcp_registry.mbt` loads records over `console/repo` and `console/server/audit.mbt` installs the
repository-backed sink); **Phase 2** added `console/durable` (read-only journal/checkpoint/transcript model)
and `GET /api/sessions/{id}/journal`; **Phase 3** added `console/repo` (domain records + persistence use cases),
so `console/server`/`console/launcher` production code has **0** direct `@db` references (was **131**/**28**)
and `@db` lives only in `console/db` and `console/repo`. **Wave 3** closes core's filesystem access:
production `console/core` is filesystem-free and keeps policy/validation/records behind three
composition-installed ports (`ConsoleAuditSink`, `McpCatalogSink`, `SecretReadPort`); the file adapters live
in `console/durable` — `retention.mbt` (ephemeral-only sweep, driven by the server API and `console/src`),
`usage_ledger.mbt` (read; core keeps the pure sum), `mcp_catalog.mbt` (`<home>/mcp` catalogs through the port)
and `secrets.mbt` (read/health; writes/deletes were still in `console/launcher` until wave 5); the server
installs all ports in `build_state`. **Wave 4** adds the **Phase 4 first vertical slice** (wave 6 below adds the second projection): `console/db` schema **v7** (`outbox`
table/index; same-transaction `refresh_mcp_catalogs` enqueue for `upsert_mcp_server`/`delete_mcp_server`/
`set_mcp_server_allowlist`/`activate_tool`/`revoke_tool`/`save_toolhost` — upserts/allowlist re-sets/toolhost
saves enqueue conservatively even when values are unchanged, missing deletes or rolled-back transactions
enqueue nothing, and a failed request can leave a pending row from an intermediate write), `console/repo/
outbox.mbt` read/mark/count use cases (no public enqueue API), and `console/server/outbox.mbt` with
`GET,HEAD /api/outbox` and `POST /api/outbox/reconcile` (strictly person-triggered; bounded; idempotent for
the produced action; `200` facts; `500` only **outbox-table** read/mark/summary errors — an
effective-control/registry load failure, catalog write failure or unknown action is a failed fact with
`200`). The explicit-boundary force-write/marking in `mcp_registry.mbt` fires when the signature changed
**or** an open `refresh_mcp_catalogs` row exists; the signature advances only after a successful write, and a
failed write warns and marks rows failed (global/session writes are both attempted and joined, so a partial
failure may leave one new file — catalogs are non-authoritative and the next boundary repairs). Startup runs
the existing explicit-boundary refresh (which may materialize catalogs and resolve open refresh rows) and
then warns when pending+failed > 0; there is no background loop or automatic reconciler. At wave 4 only derived MCP
catalog projections were outbox-backed (wave 6 adds tool active dirs below); rows are never pruned yet; there is no outbox UI; pre-existing
cross-store rollback gaps outside the catalog projection remained (wave 6 replaces the tool revoke "remove active dir before DB revoke" gap
with DB-first + visible repair; the toolhost start/stop-before-row gap remains). The **remaining main** file/blob
store still lives in `console/launcher` (Phase 2 remainder). **Wave 5 — Phase 2a (2026-12-28)**
moves the console secret store and tool artifact store to `console/durable`: `secrets.mbt` is now
the sole owner of secret values (`is_secret_id`/`secret_write`/`secret_delete` plus the existing
read/health; async `@afs`, sync `x/fs`, same `0600`/`0700`/atomic/error behavior;
`console/launcher/secrets.mbt` deleted, server `registries.mbt` calls `@durable`), and `tools.mbt`
owns manifest validation plus the candidates/active store (`console/launcher/tools.mbt` deleted;
server `tool_control.mbt` and `mcp_registry.mbt` call `@durable`; launcher keeps
`@launcher.now_seconds`/`random_id`/`sha256_hex` and imports durable test-only). No schema, API,
route, audit action, WIT or interface change; tests move 10 from launcher to durable with no net
total (launcher 146 at wave 5, durable 37; MoonBit 831 at wave 5; the later Windows-safe test
port adds 2 launcher skill-symlink tests → launcher 148 / MoonBit 833). The layer gate still prints 7 `ok` lines and walks
**94** production files / 8 manifests (net −1: launcher loses two files, durable gains
`tools.mbt`); the security gate scans both `@fs.` and `@afs.` writes and allows durable writes
only in `console/durable/{retention,mcp_catalog,secrets,tools}.mbt`. The remaining target
repository/runtime/durable ports for the remaining file/store operations and the Postgres seam
remain Phase 3 debt, and the rest of Phase 4 (outbox rows for other cross-store projections,
pruning, UI, background/automatic reconciler) remains debt; tool
manifest validation now lives with the durable store rather than core (core policy/validation
target debt).
**Wave 6 — Phase 4b (2026-12-28): tool active-directory outbox + DB-first revoke.** The outbox
tracks a second derived projection, `<home>/tools/active/` (`sync_tool_active`, target
`tools/active`; new constants in `console/db` and `console/repo`; schema stays **v7**, no
table/index/migration change). `activate_tool`/`revoke_tool` enqueue **two rows each in one
transaction** (`refresh_mcp_catalogs` first, then `sync_tool_active`, same `created_at`/reason;
failure of either rolls the tool/grant/revocation and both rows back); the other four mutations
keep one refresh row. `console/durable/tools.mbt` adds `ToolActiveSpec`, validated
`read_tool_candidate_artifact` (id/lstat/size/UTF-8/manifest/digest checks, no symlink following,
writes nothing; used by operator grant instead of the server's removed direct `@fs` reader) and
`sync_active_tools` (full idempotent sync: names and duplicate name/id validated up front — tool-id
format is checked when the candidate is read; **each candidate manifest `name` must equal the
desired active name** — mismatch is a per-tool error with last-good preserved and others
proceeding; non-desired entries incl. stale/orphan/hidden
`.tmp-*`/`.old-*` removed first with symlinks unlinked, never followed; desired tools materialized
atomically `0755`/`0644`; per-tool failures joined; last-good dir preserved; symlinked/non-dir
roots refused; empty specs create no `tools/`/`active`; candidates never deleted). Server
`mcp_registry.mbt` adds `load_active_tool_specs`/`sync_tool_active_dirs`/`refresh_tool_active_dirs`
and the package-level **process-local** `@async.Mutex` `tool_active_lock`; `tool_control.mbt`
acquires the lock **before** the pending/live status check and holds it across candidate
read/pre-materialize, DB commit and active-dir sync + marks for grant, auto activation and revoke
(concurrent second grant → one 200, one 409; stale DB snapshot cannot re-materialize a revoked
tool or mark newer rows done); a failed DB activation rolls back through a **DB-derived**
active-dir refresh (pending orphan removed, other active tools preserved; no blind
remove-by-name). It pre-materializes before DB, syncs after committed activation/auto-activation
(warn/failed fact, never a post-commit 500) and revokes **DB-first** (DB failure leaves the dir
untouched/500; committed revoke with sync failure returns 200, DB revoked, catalog removes the
tool when its refresh succeeds, failed `sync_tool_active` row retried at startup/reconcile; old
pre-DB `remove_active_tool` gone); `outbox.mbt` handles `sync_tool_active` (load DB active tools
→ durable sync → mark only that group's ids, under `tool_active_lock`; load/sync failure is a `200`
failed fact; only outbox-table read/mark/summary errors are 500; both actions at most once per
batch; no facts/grants/toolhost/audit/journal changes, no toolhost start/stop). Startup runs
`refresh_tool_active_dirs` (self-locking) **before** the existing lazy toolhost start/refresh check (repairs
DB-active dirs, removes orphans/hidden entries, resolves open sync rows; sync itself never
starts/stops; the existing lazy rule may then start the managed toolhost when active dirs remain
nonempty on the socket backend; external override/Noop unaffected; **a failed startup sync does
not block the lazy rule**), then provider reload, catalog
refresh and the startup report; fresh-home baseline stays one done `toolhost` row and no
`tools/`/`tools/active` dirs; the warning text ends `retries host-owned projection writes (MCP
catalogs, tool active dirs)`. Compatibility: an older wave-5 v7 console treats
`sync_tool_active` as an unknown action failed fact and does not maintain active dirs (no data
loss). **Residuals:** a persistently failing revoked active-dir removal can leave a stale dir
that a hot-reloading toolhost may still serve until a boundary/reconcile succeeds (catalog no
longer advertises it; failed fact visible); last-good active bytes can still be served while a
candidate read fails; `lstat` non-not-found errors are treated as `Unknown`/absent (host-FS
EACCES/EIO edge); a failed startup sync does not block the lazy rule; candidate read is
lstat-then-read (TOCTOU); the toolhost scans hidden/symlinked entries (pre-existing); the lock is
process-local only (one console process per home; no cross-process lock). Tests: db +1, repo +1,
durable +5 (tools 6→11), server +9 (outbox 7→13, tool_control 6→9); console **560**, native **622**,
MoonBit **849**; shell **1931**/Node **151**; production files **94**; layer gate 7 `ok`/94/8.

**Agent bash basics closure (2026-12-28; P0/P1 containment + residual-closure + nested-bwrap + Freehand-alignment + timeout-fact follow-ups).**
`kernel/src/prompt.mbt` states the contract factually — capabilities, defaults, bounds, paths
and wire shapes, not workflow advice (Freehand check:
[architecture — Agent shell contract](architecture.md#agent-shell-contract)): fresh `bash -lc`
per `exec` in the task workdir (`$PWD, and $LIMES_WORKDIR on the local runtime`; "Each exec is a
fresh shell in the task workdir: cd and environment exports do not persist to the next
command"; "a command changes directory or environment with cd or inline assignments"), stdin
`/dev/null`, `timeout_s` default 120 when unset (clamped to 1–86400; "timeout_s sets its
deadline" — a default, not a fixed policy), combined output
capped at 1 MiB with `[output truncated at N bytes]` then `[exit N]`, local shell/agent task
`workdir` inside the task workdir or a remote shell task's absolute POSIX sandbox workdir, the
log path shown as `$LIMES_SESSION_DIR/log/tasks/<id>.out` ("readable with a normal command; a
remote provider's path may be a URL"), `background:true` as a plain shell task, the batch
all-or-nothing background rule (put `background` on every command; mixing rejected), a local
shell task timing out ending cancelled like a cancel with `[killed after Ns timeout]` at the end
of its log, "A foreground command belongs to the turn; a task outlives it", the batch/task
field rules (exec/batch take no workdir/env; batches/tasks take no stop fields or top-level
background; tasks take no env; `done` takes no workdir/env/background/
watch), and the process-namespace claim qualified with "When the host allows it". The "send two
replies", "combine them in one line", "use the task action…", "rather than polling" and "set
timeout_s to the time it deserves" advice is gone; the prompt test asserts its absence.
`crates/host/src/agent_host.rs` closes stdin for plain/batch commands (`run_shell`), keeps
partial output plus `[killed after Ns timeout]` and exit 124 on a plain/batch deadline
(`cap_pipe_output`), resolves/creates local task workdirs inside the session workdir
(`resolve_task_workdir` — relative, or absolute within; `..`, root/prefix and symlink components
refused; used for both local shell and agent tasks), validates a **remote** shell task's
`workdir` as POSIX (`remote_shell_workdir`: trimmed; blank → `None`; must start `/`; relative and
Windows-style `C:\work` refused with `a remote shell task's workdir must be an absolute path in
the sandbox`) and passes it as the provider `cwd` (`spawn_remote_shell` → `SpawnSpec.workdir`;
`sandbox_opensandbox.rs` applies it as `cwd`; no local containment/creation on the remote path).
`run_shell_report` now returns whether the deadline fired; `agent_host.rs` appends timeout,
pattern, hang, reader-drop and human-stop markers through `append_marker` (and `tasks.rs` uses
`append_log_marker`) without doubling a trailing newline or adding a leading newline on empty
output (`before` → `before\n[marker]`, `before\n` → `before\n[marker]`, empty → `[marker]`), so a
timed-out task log is `before-task-timeout` then `[killed after 1s timeout]` with no blank line
(`wc -l` = 1; the Rust timeout test asserts `outcome.output == "before\n[killed after 1s
timeout]"`). A timed-out **local** background shell task's wire state stays `Cancelled` (WIT
has no timeout state), while the timeout is a durable host fact in three layers: the log marker,
the task ledger `log/tasks/index.jsonl` end event (`"timed_out": true`, set by `record_end`
from the runner's `timed_out` flag and replayed from the ledger on resume), and the session
journal `task.finished` (`"timed_out": true` when `Tasks::timed_out(id)` says the task's own
deadline fired, with `status` remaining `cancelled` and detail empty; absent on cancel/person
stop). The terminal is observed through poll/wait/cancel/all: `work.all` (`task all`) also
records terminal `task.finished` facts for every terminal local or remote task it observes,
through the same `journaled_tasks` seen set as poll/wait/cancel (whichever call observes a
terminal first writes it; `all()` reads the task table's `timed_out` for local tasks and uses
false for remote tasks, so a listing-only model still leaves the outcome in the journal and a
remote task records status but never `timed_out`). An explicit cancel or person stop records no
`timed_out`; a remote provider's timeout
state/log is provider-side (OpenSandbox maps exit 124 to `Done`; no host marker, `timed_out` or
URL log). The model still sees only the marker and `Cancelled` state; the ledger/journal facts
are host/person facts (no auto-retry/auto-cancel/stop decision; Freehand check:
[architecture — Agent shell contract](architecture.md#agent-shell-contract)).
`command_env` sets `LIMES_WORKDIR` to the command's actual absolute workdir
for local plain exec, shell tasks with a `workdir`, and agent children (matching `$PWD`).
`crates/host/src/tasks.rs` resolves an agent task's workdir synchronously in `spawn_agent`
before recording it, so a rejected task leaves no meta/ledger row, task directory, log or file.
`crates/host/src/bwrap.rs` (`BwrapPlan::build`) additionally refuses a workdir equal to/inside
the session directory or a symlinked workdir/session directory; the "session root unmounted"
guarantee assumes the session directory is outside the bound workdir (deployment `/state` vs
`/work`). The CLI's nested `LIMES_HOME=$work/.limes` layout is now hidden with a fresh tmpfs
instead of exposed: `hidden_paths(workdir, session)` returns the home when it is strictly inside
the workdir (`--tmpfs <home>` after the workdir bind, then only `memory/`, `log/tasks/`,
`skills/` and read-only catalogs are bound back inside); when `LIMES_HOME` *is* the workdir, it
returns every existing private home tree — `sessions/`, `human/`, `audit/`, `files/`,
`uploads/`, `workspaces/`, `ephemeral/`, `mcp/`, `tools/` — which `Layout::hide` mounts with a
fresh tmpfs, while `hidden_files` returns existing `console.db`, `console.db-wal`,
`console.db-shm` and `host-bridge.json`, which `BwrapOptions.hide_files`/`Layout::hide_file`
replace with a read-only `/dev/null` bind (`--ro-bind /dev/null <path>`); the model's own files
in the workdir (e.g. `keep.txt`) stay visible and writable. A home outside the workdir or a
workdir inside the home needs no hiding. `BwrapOptions.hide_paths` carries the paths, and
`Layout` tracks hidden roots (and `hide_file`'s `/dev/null` ro-bind) so binds/`--dir` inside
the tmpfs are emitted correctly and the session root itself is never bound. Residuals: hidden
dirs appear as empty mountpoints (contents hidden), root files outside the known private list
remain workdir content, and an entry named like one of those private trees/files is treated as
host state and hidden, so a model file with one of those names is hidden too — keep
`LIMES_WORKDIR` separate from `LIMES_HOME` for a clean model tree (Freehand: the model's own
workdir files remain and host state is hidden regardless). `kernel/src/protocol.mbt` rejects
unsupported fields instead of dropping them: `has_value` treats `null` as absent,
`parse_background` rejects a non-boolean `background`, `task_extra_error` refuses task
`background`/stop fields/`env` (`bad-background`/`bad-task-watch`/`bad-env`), a non-spawn task
op's `workdir` is `bad-workdir` naming the op (`workdir belongs on a task spawn, not on op
<op>`), `compile_batch` refuses per-command `workdir`/`env`/stop fields (with the command
index), a mixed background/foreground batch is `bad-batch-mix` (`a batch is either all
background or all foreground; mixed batches are rejected`; homogeneous all-background/all-foreground
batches are accepted), `done` rejects `workdir`/`env`/`background`/`watch` with
`bad-workdir`/`bad-env`/`bad-background`/`bad-watch`, watch fields on batch/task/background/done
are refused by presence (including `null`/`false`/empty), and `step` refuses exec/batch
`workdir`/`env` (`bad-workdir`/`bad-env`), batch top-level stop fields (`bad-batch-watch`) and
top-level `background` (`bad-batch-background: a batch has no top-level background: background
belongs on each command`, per-command background still accepted),
non-string task `workdir` (`bad-workdir`), `background:true` with stop fields (`bad-background:
background work is a plain shell task: stop_on, hang_s and stream apply only to a single
foreground exec`) and null stop fields on a single exec (`bad-stop-on`/`bad-hang`/`bad-stream`),
while `background:null`/`workdir:null` count as absent. The `task.requested` journal event carries the
requested `workdir` (null or string; `jq` path `.data.workdir`); the resolved actual directory is
in a local shell task's `exec_log` and in an agent task's child command facts only when the
child runs commands (`task.started` has no workdir; a remote shell task's provider `cwd` is not
recorded). `kernel/loop/loop.mbt` renders task `at`/log paths as `$LIMES_SESSION_DIR/...`
(absolute paths/URLs unchanged) and prints a finished shell task's line in `task all` without a
duplicate `at`, a finished agent task with `$LIMES_SESSION_DIR/agents/agent-1`, and running/
cancelled tasks with `$LIMES_SESSION_DIR/log/tasks/1.out`; an all-background batch lists both
tasks with their log paths. Tests: kernel
prompt contract test +1 (`prompt: bash basics are stated honestly`; wasm only; count unchanged,
assertions extended with the factual wording and no-workflow-advice checks), the replaced
protocol test covers strict rejections (mixed batches, non-spawn workdir, `done` extras,
watch-field presence) with the factual `bad-batch-mix`/`bad-background`/`bad-batch-background`
strings and accepted forms (homogeneous
all-background/all-foreground batches, per-command batch `background`, task `workdir`,
`null`/false), Rust host unit test +1 (`plain_exec_deadline_timeout_keeps_partial_output`,
asserting the exact `before\n[killed after 1s timeout]` output), bwrap
unit tests for the in-session/symlinked workdir or session refusals (the extended
`a_session_inside_the_workdir_is_bound_after_the_workdir` test pins `hidden_paths`, the work
bind → home tmpfs → memory bind order and that the session root is never bound; no new test
function, so Rust stays 266; the two timeout-fact assertions extend the existing host tests),
`tests/host_tests.sh` +31
host-test assertions (234 `ok` lines: stdin EOF on plain and batch, timeout partial output +
marker on plain and batch, shell-task workdir + parent untouched, `$LIMES_WORKDIR` parity,
escaping shell/agent workdirs rejected with no side effects, a rejected workdir starts no task
and creates no agent session, unsupported fields including mixed
batches and non-spawn workdir rejected with reasons and no command run, timed-out task log
partial output + deadline marker with no blank line (`wc -l` = 1), explicit cancel log no
marker, a timed-out task recording `timed_out: true` in journal and task ledger (`true|true`),
an explicit cancel recording no `timed_out` in either (`absent|absent`), the host timeout test
observing the deadline through `task all` alone (`a job deadline cancels it on its own (observed
through task all)`) with `#1 cancelled at ...`, journal requested `workdir`,
`task all` log path once plus finished agent, running and cancelled task paths, an
all-background batch starting both commands as `[task N] at $LIMES_SESSION_DIR/...` with both
logs and both `task all` entries, readable task log path, background+stop rejection; the host
stop test waits for `host.pid` before `limes stop`) and `tests/local_sandbox_tests.sh` +15 bwrap
assertions (63 `ok` lines with bwrap: task workdir in its subdirectory, session root hidden,
escape rejected without touching the session root, six nested-`LIMES_HOME` assertions —
nested CLI run/summary, workdir cwd, hidden session records and home state, readable
`$LIMES_TRANSCRIPT` inside the hidden home, writable workdir — and six same-home assertions
for `LIMES_HOME == workdir`: run/summary/cwd, session records + private home trees +
`console.db` hidden, `$LIMES_TRANSCRIPT` readable, and the model's own `keep.txt` writable),
and `tests/llm_tests.sh` +2 test cases (21→23: the second-overflow scenario; the protocol
unknown-action test expects `exec, task or done`, with `job`/`subagent` legacy aliases still
accepted).
Current totals: **850** MoonBit
(wasm 117 / js 111 / native 622; console 560 unchanged), **266** Rust, **1979** shell checks;
Node 151, production files 94,
layer gate 7 `ok`/94/8 and security gate 6 ok/94 unchanged. Residual edges (no per-command
`workdir`/`env` on `work.execute`/batch, now rejected; batch/task stop fields rejected; remote
`workdir` is provider-defined, POSIX absolute-only, with no local containment/creation; remote
`$LIMES_WORKDIR`/`$LIMES_SESSION_DIR` may differ; a nested `LIMES_HOME` is hidden with a fresh
tmpfs, and when `LIMES_HOME == workdir` existing private home trees and
`console.db`/`console.db-wal`/`console.db-shm`/`host-bridge.json` are hidden while the model's
own workdir files stay visible; hidden dirs appear as empty mountpoints, root files outside
the known private list remain workdir content, and a model entry named like one of those
private trees/files is treated as host state and hidden too — keep `LIMES_WORKDIR` separate
from `LIMES_HOME` for a clean model tree; local background
timeout wire state stays `Cancelled` while its log, task ledger and journal record the timeout
(a remote timeout is provider-side, with no host marker or `timed_out`); remote
`Task.at` is a URL; streaming truncates tail only; no PTY/interactive stdin; `&` not a lifecycle)
are in [limitations](limitations.md#runtime-loop-and-sandbox) and
[operations](operations.md#what-one-command-is-agent-bash-basics-closed-2026-12-28).

**Agent-kernel Freehand alignment (memory/overflow) follow-up.** `kernel/loop/loop.mbt` no
longer trims or rewrites the transcript on context overflow: on a provider `context-overflow` it
appends one factual `[harness]` note ("the request was too large for this model; the oldest
messages were omitted from this request only. Your transcript file is unchanged and is yours to
edit.") and sets a request-view flag so the NEXT `@llm.complete` payload is
`@protocol.messages_json(@protocol.trim(msgs, 8))` (system + most recent 8 messages); the
transcript keeps every message. A second `context-overflow` while the request view is bounded
returns the typed error instead of deleting memory: the run exits 1 with `the model call failed:
context-overflow`, the transcript still keeps every message (including the early output and the
one `[harness]` note), the recovery request omits the oldest messages, and no third request is
made. `wire.trim` is request view only (its
comment says so). There is no threshold compaction, automatic summariser or old-message
deletion; the model edits its own memory. The loop's `[harness]` notes now carry the factual
wire wording: mixed batch `a batch is either all background or all foreground; mixed batches
are rejected`, malformed batch `malformed batch: commands must be a list of command objects`,
shell harness `a shell task has no harness field`. The protocol unknown-action message is
corrected to `unknown-action: action must be exec, task or done, got: <x>`; canonical actions
are `exec`, `task` and `done`, `job` and `subagent` remain accepted legacy aliases, and `retry`
is the rejection envelope. Tests: `tests/llm_tests.sh` (run by `just
test`/`just check`) goes **21→23** (same 3 overflow checks plus the second-overflow scenario,
new labels); its first overflow
scenario runs five exec turns, a 400 overflow and done and asserts run exit 0, summary
`recovered without deleting memory`, and `context overflow keeps memory and retries with a
bounded request` = `yes|no|yes|yes|7` (`kept-early` in the transcript, absent from the recovery
request, note in both, 7 requests); the second-overflow scenario asserts `a second context
overflow fails the run with the typed error` = `1|yes` and `a second overflow keeps memory and
makes no third request` = `yes|yes|no|7`; the old "recovered after trimming"/"trimmed its memory
and said so" labels are gone. Shell goes **1977→1979**; MoonBit **850** and Rust **266** are
unchanged. Full
model/environment split:
[architecture — Freehand check (agent loop)](architecture.md#freehand-check-agent-loop).
`scripts/check-console-layers.sh` gates the SQLite/core/@db rules and core's no-`@fs` rule, and holds the
server/launcher ceilings at **0/0**. Schema/DB detail:
[operations](operations.md#console-state-store-sqlite-wal),
[architecture](architecture.md#storage-and-trust-domains-sqlite-wal-plus-files),
[architecture storage layers](architecture.md#storage-layers-durable-facts-and-the-sqlite-control-plane),
[ADR 0037](adr/0037-durable-and-sqlite-layers.md).

```bash
just moon-check     # moon check --deny-warn across the workspace
just moon-test      # moon test across the workspace (wasm + native + js + native console/edge)
just edge-test      # optional edge protocol suite against a mock console
just provider-test  # DB provider/MCP registries, write-only secrets and keyless gateway lease
just moon-info      # pkg.generated.mbti for all six modules
just moon-info-check # fail if the tracked first-party interfaces drifted (runs in just check)
just moon-info-update # refresh the tracked interfaces after an intentional API change
just moon-fmt       # format first-party sources (including the console packages)
just moon-fmt-check # report formatting drift; runs in just check
just ui-check       # moon check ui (the UI module alone)
just gateway        # host/test gateway artifact (dynamic glibc); just gateway-musl for the Alpine one
just gateway-tls-test # the offline HTTPS smoke against the host gateway (also in just check)
just moon-console   # build/console/limes-console for local work
just edge           # build/edge/limes-edge (debug; optional)
```

MoonBit tests live in `*_test.mbt` (blackbox: public API) and `*_wbtest.mbt` (whitebox: private members): console
`core`/`session` blackbox, `launcher`/`server`/`src`/`db`/`durable` whitebox (native only); gateway tests are
`gateway/src/*_wbtest.mbt`, split out of `main.mbt`. `just check` runs `just moon-check` and `just moon-test` first
with `--deny-warn` for all six modules. Two warning classes are silenced only in non-first-party code:
`kernel/async-core` silences `deprecated` in its `moon.pkg` (core 1.0 renames; its README forbids hand-edits), and
generated FFI packages silence `unused_async` via `scripts/gen-abi-shim.sh`.

A fresh checkout needs network once: UI pre-1.0 mooncakes packages, the console's `moonbitlang/moonback@0.9.0` +
`moonbitlang/x@0.5.9`, and the optional edge's `moonbitstack` packages; `moon test` fetches them, and CI runs
`moon update` before `just moon-test`. Kernel and gateway stay offline (no third-party dep / core only).
`just gateway-musl` needs a musl C toolchain (e.g. `musl-tools` on Debian/Ubuntu; installed in CI); `just gateway`
links host glibc and dlopens `libssl.so.3` ([gateway/README.md](../gateway/README.md) explains both artifacts).

Public interfaces are gated: the twenty first-party `pkg.generated.mbti` files are tracked (eight kernel
packages, `gateway/src`, `ui/src`, `console/src`, `console/server`, `console/core`, `console/launcher`,
`console/session`, `console/db`, `console/repo`, `console/durable`; list `INTERFACES` in the justfile);
`just moon-info-check` runs in `just check`
after the tests and fails on drift; `just moon-info-update` refreshes after an intentional API change. Formatting
is gated by `just moon-fmt-check` in `just check` and CI after the tests; the canonical form was applied in one
migration commit (mostly `Int`/`UInt` -> `Int32`/`UInt32` annotations and redundant `moon.pkg` aliases), so the
check is whitespace-only and scoped to first-party source only (excluding `kernel/gen*`, `kernel/async-core`,
`kernel/interface` and `kernel/world`).

`moon` writes to `_build/`; use `--target-dir <dir>` (e.g. `moon test --target-dir /tmp/limes-moon`) for a scratch
run. Artifacts land in `_build/<target>/release/build/limes/{kernel,gateway,ui,console,edge}/...`, the paths the
`just kernel`, `just gateway`, `just ui`, `just moon-console` and `just edge` recipes copy from.

## Console development

```bash
just moon-check                      # type-check the whole workspace, console included
moon test console/core               # one package's tests (also session, launcher, server, src, durable)
just console-check                   # type-check all eight console packages (incl. console/repo, console/durable)
just console-test                    # run all eight console packages' tests (incl. console/repo, console/durable)
just moon-console                    # build/console/limes-console (alias: just console)
just moon-console-smoke              # real loopback smoke of that binary
just moon-console-golden             # contract harness against console/tests/golden/
just bridge-test                     # P2: built Linux bridge binary E2E with a scripted picker
```

- **CLI contract.** `console/src/cli.mbt` defines the commands and flags (`serve`, `setup`, `start`, `down`,
  `bridge`, `version`, `help`); `--help` is what scripts/docs rely on; person guide:
  [local-first](local-first.md).
- **One MoonBack contact point.** Only `console/server` imports `moonbitlang/moonback`; `console/src`, `core`,
  `launcher`, `session`, `db`, `repo` and `durable` stay framework-free. `scripts/check-console-security.sh` gates
  MoonBack confinement, provider-key/process names outside `launcher`/`src`, and the file-write allow-list
  (`console/db` for `.imported` renames; `console/durable/{retention,mcp_catalog,secrets,tools}.mbt` are the
  only durable writers and core writes no files; wave 5 scans both `@fs.` and `@afs.` writes; no vendored
  `sqlite3.c`). The durable secret store is the only secret-value reader/writer (`console/durable/secrets.mbt`).
- **Storage-layer gate (ADR 0037).** `scripts/check-console-layers.sh` (run in `just check`) enforces: only
  `console/db` imports `moonbit-community/sqlite3`; `@db`/`limes/console/db` are confined to `console/db` and
  `console/repo` (server/launcher manifests keep `console/db` only in `for "wbtest"` blocks); `console/core`
  production code (and `pkg.generated.mbti`) and `console/durable` import no `console/db` and mention no `@db`;
  **production `console/core` performs no filesystem I/O (`@fs` is test-only in core)**; and the direct `@db`
  counts in `console/server` and `console/launcher` are **0** (ceilings 0/0; a regression fails). It prints
  **7** `ok` lines and walks **94** production files / 8 manifests (wave 4 added `console/db/outbox.mbt`,
  `console/repo/outbox.mbt`, `console/server/outbox.mbt`; wave 5 removes
  `console/launcher/{secrets,tools}.mbt` and adds `console/durable/tools.mbt`, net −1; wave 6 adds no
  file). This gate is separate
  from `check-console-security.sh`; source checks are not a substitute for tests or smoke.
- **Two session readers.** Rust `crates/session` (CLI + `limes watch`) and MoonBit `console/session` share the
  `tests/fixtures/sessions/` parity corpus pinned in `just check`; the golden harness covers the console end to end
  ([ADR 0023](../docs/adr/0023-two-readers-one-contract.md)).
- **Tests and harness.** Package tests run in `just moon-test`/`just console-test` (`console-test` runs all eight console packages, including `console/repo` and `console/durable`); the outer contract is
  `console/tests/`: 43 black-box loopback cases, golden-compared with `console/tests/golden/` — all 43
  candidate-recorded as of ADR 0035 (the 18 originally oracle-captured and 25 candidate-recorded
  cases were re-recorded; 3 earlier candidate
  snapshots + 22 re-recorded on 2026-12-21 for the DB-backed store and `console.db` error text: 17 previously
  oracle-captured, 5 earlier snapshots re-recorded again; `recordedFrom` provenance and per-case lineage:
  [console/tests/README.md](../console/tests/README.md)). `just moon-console-golden` wraps it (`run.sh` defaults to
  golden without an oracle binary); CI and release run it and `just moon-console-smoke` outside `just check`.
  Runtime-protocol differences are advisory unless `--strict-runtime-protocol`; new cases use
  `run.sh --record-golden --case/--group` ([ADR 0024](../docs/adr/0024-candidate-recorded-goldens.md)); oracle
  modes (`--oracle-bin`, `--oracle-only`, `--write-golden`) remain for an externally supplied Rust binary, and
  `console/tests/run.sh --write-golden` rewrites `console/tests/golden/`.

### Local host bridge development (P2)

The P2 bridge ([ADR 0034](../docs/adr/0034-local-host-bridge.md)) is a loopback HTTP service the **browser** calls
directly; the console server never calls it and stays read-only/no-spawn. Linux: `console/src/bridge.mbt`
(protocol, walker/hash, grants, picker, `bridge` CLI) + `console/src/start.mbt`/`bootstrap.mbt` (`start`/`down`);
Node: `tools/limes-launcher/lib/bridge.mjs` + `lib/bridge-main.mjs` (`bridge` child, state file, `up`/`down`),
wired through `lib/entry.mjs`/`lib/cli.mjs`/`lib/args.mjs`; state file `<state-dir>/host-bridge.json`, `0600`,
`{pid,url,origins,started_at}`, no token. The UI client and Open a folder / Save to folder views are in `ui/src/`;
neither token reaches the other side. Flow and limits:
[local-first](local-first.md#the-local-host-bridge-p2-open-a-folder--save-to-folder),
[operations](operations.md#local-host-bridge).

```bash
just bridge-test                 # built Linux bridge binary + scripted LIMES_HOST_BRIDGE_PICKER
moon test console/src            # bridge protocol/lifecycle/picker/CLI unit + loopback tests
bun test tools/limes-launcher/test   # Node bridge + launcher lifecycle tests (151: 151 pass on POSIX; 138 pass + 13 POSIX-only skips on Windows)
just ui-test                     # jsdom wire test with a fake bridge server
```

- **Headless picker.** `LIMES_HOST_BRIDGE_PICKER` or `--picker CMD` names a host-owned command printing the chosen
  directory on stdout's first line; it receives `LIMES_HOST_BRIDGE_PURPOSE` (`snapshot`/`save`). Suites script the
  picker; install `zenity` or `kdialog` on Linux (auto-detected) or use the override; Windows uses PowerShell
  `FolderBrowserDialog` (injectable in tests, not run on a Windows runner).
- **Where the rules live.** Skip/secret lists, defaults (`LIMES_HOST_BRIDGE_MAX_FILES` 200,
  `LIMES_HOST_BRIDGE_MAX_BYTES` 128 MiB, `LIMES_HOST_BRIDGE_MAX_FILE_BYTES` 32 MiB), changed-since-snapshot and
  path/symlink checks are in [ADR 0034 §2](../docs/adr/0034-local-host-bridge.md#2-browser--bridge-protocol-v1) and
  tested at four layers: `console/src` package + loopback, Node `bridge.test.mjs`, built-binary
  `tests/host_bridge_tests.sh` (in `just check`), UI js/wire; the Docker/CI-only container smoke
  (`tests/console_container_tests.sh`, not in `just check`; CI `packaging` + release `publish`) adds `host_bridge`
  lifecycle checks.
- **No DB/audit work.** The bridge holds no DB and no console audit rows; Open a folder reuses upload/create
  (`attach` audit on create), Save to folder reuses artifact download (`artifact_download`); no table, migration or
  audit action for P2, grants in memory, no folder path persisted.
- **Console env.** `LIMES_HOST_BRIDGE_URL`/`LIMES_HOST_BRIDGE_TOKEN` are validated in `console/core/config.mbt`
  (both or neither, loopback URL, 64-hex token, redacted Debug); `GET /api/host` reports `host_bridge` only there.
  `start`/`up` forward them only when the bridge is healthy; a bridge failure warns and continues
  (`host_bridge: null`).

## Tool-loop development

The Wasm tools closed loop (`limes-forge` → `limes-toolhost` → console DB/secret store → gateway → `limes-mcp`) has
recipes and suites; person guide: [mcp](mcp.md#the-tool-loop-closed) and
[local-first](local-first.md#tools-wasm-tool-artifacts); decisions:
[ADR 0029](../docs/adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md),
[ADR 0033](../docs/adr/0033-model-proposed-tool-sedimentation.md) and
[ADR 0035](../docs/adr/0035-person-console-registries-and-toolhost.md). Phase 1's model-proposed path is canonical in
[mcp](mcp.md#model-proposed-tools-adr-0033-phase-1) and
[operations](operations.md#the-wasm-tool-loop-build-serve-register-call): `limes_control`/`tool.propose` on
`POST /mcp` → `schemas/tool-manifest.v1.json` validation + digest/size caps (`console/durable/tools.mbt`) →
candidate under `<home>/tools/candidates/` → `console.db` schema v7 → active under `<home>/tools/active/<name>/` →
the managed local `limes-toolhost` container (`serve --tools-dir /tools`) at `/mcp/<name>`, via **Proposals**
(`ui/src/proposals.mbt`) or `/api/tool-proposals`, with catalogs at `<home>/mcp/catalogs/<session>.json`. Person
MCP servers are rows in `mcp_servers` + credentials in the console secret store, managed in the **MCP** view or
`/api/mcp-servers`; `LIMES_TOOLHOST_URL` overrides the managed toolhost for tests/hand-run toolhosts. The toolhost
has no DB, compiler or key; `serve <manifest...>` remains for manual/external artifacts.

```bash
just forge           # build/forge/limes-forge (native, for local work)
just forge-static    # build/forge/limes-forge-static: static, what limes:code-moonbit copies
just toolhost        # build/toolhost/limes-toolhost (Rust release)
just toolhost-musl   # build/toolhost/limes-toolhost-musl: static, what the images copy
just image-toolhost  # limes-toolhost:dev: static toolhost + moonrun, no compiler, no key
just image-code-moonbit # limes:code-moonbit: the builder image (MoonBit + forge + toolhost)
just tool-test       # builder -> manifest -> digest -> toolhost -> MCP (artifact suite)
just tool-loop-test  # end-to-end: build -> person MCP server + write-only secret -> serve -> hot add -> call,
                     # plus model-proposed auto/pending -> grant/reject/revoke -> call -> session/shared/no-toolhost
```

- **Control/person API.** `console/server` owns `/mcp`, `/api/tool-proposals` and the ADR 0035 person APIs
  (`/api/providers`, `/api/mcp-servers`, `/api/secrets`, `/api/skills`, `/api/toolhost`) with rules in
  `console/core`/`console/db`; `console/durable/tools.mbt` owns validation and the host-owned `<home>/tools/`
  store (wave 5 moved it out of the launcher; the server calls `@durable` for the store/types/constants and
  keeps `@launcher.now_seconds`/`random_id`/`sha256_hex`); `console/durable/secrets.mbt` owns the secret store
  (`console/server/registries.mbt` calls `@durable.is_secret_id`/`secret_write`/`secret_delete`), while
  `console/launcher/skills.mbt` and `console/launcher/toolhost.mbt` own skill import and the managed
  toolhost container. The gateway's only addition is `session_header`: `x-limes-session-id` from its session config when the
  console's `limes_control` lease says true, never for external servers. Directory mode: `crates/toolhost`
  (`serve --tools-dir`; tests in `crates/toolhost/tests/serve_dir.rs`).
- **`limes-toolhost register`** (`crates/toolhost/src/register.rs`): manifest → legacy server entry + `sessions`
  allowlist, digest-verifying, idempotent/atomic; `--print` previews. Its registry file is no longer read by the
  console (ADR 0035); it remains a helper for tests/manual transcription. Tests: `cargo test -p limes-toolhost`,
  `just tool-test`. The console remains validator/catalog generator (reserved `limes_control`/`limes_tool_*`
  rejected).
- **Images.** `limes:code-moonbit` (`just image-code-moonbit`) copies `forge-static` + `toolhost-musl`;
  `limes-toolhost:dev` (`Containerfile.toolhost`) is static toolhost + `moonrun`, no compiler/key; the console
  manages it with `--tools-dir /tools` (active dir read-only at `/tools`) and `LIMES_TOOLHOST_IMAGE` overrides the
  image. Release publishes the same Containerfile as `ghcr.io/xudaotutou/limes-toolhost`; the builder image stays
  CI-only. Its network rule (loopback host, `0.0.0.0` on the private network, no published port) is in
  [deploying](deploy.md#tools-and-the-toolhost-image); `LIMES_ALLOW_FORGE` backs the `forge` grant best-effort for
  direct `limes-forge` commands (`crates/host/src/agent_host.rs`); the image is the real gate. K8s:
  `deploy/toolhost-k8s.example.yaml` (unchanged this iteration), [k8s/README.md](../k8s/README.md#tool-sedimentation-phase-1-adr-0033).
- **Hot reload.** There is no registry file. Every MCP-touching request re-derives control from `console.db`
  (layers DB MCP servers, active DB tools and `limes_control`), and server/tool changes rewrite global and
  per-session catalogs; a rejected update keeps the prior row. Grants/revokes rewrite catalogs; the managed
  `--tools-dir` toolhost rescans the active directory next request. No polling thread.
- **Env for the tool plane:** `LIMES_TOOLHOST_URL` (external override only; unset = managed local container),
  `LIMES_TOOLHOST_IMAGE` (managed image, default `limes-toolhost:dev`), `LIMES_TOOL_AUTO_GLOBAL`
  (empty-permission auto scope shared instead of session), `LIMES_TOOL_PROPOSALS` (default on; off disables
  `/mcp` proposals/`limes_control`), `LIMES_LAUNCHER_MCP_INTERNAL_URL` (console self URL for `limes_control`),
  `LIMES_MCP_INTERNAL_TOKEN`, `LIMES_CONSOLE_SECRETS_DIR` (secret store); `limes-console start` forwards the
  `LIMES_TOOL_*` names and sets the store path. The DB registry is always loaded (`McpControl::from_rows` is enabled even with zero servers), so every control change rewrites `<home>/mcp/catalog.json` and the per-session catalogs; an empty registry clears stale entries instead of leaving old servers visible. With proposals off and no enabled server/tool the catalogs are empty.
- **No typed `tools` import.** The five-import contract is final; the constrained `limes-mcp` bridge is the call
  path ([ADR 0029](../docs/adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)).
- **E2E:** `tests/tool_loop_tests.sh` (in `just check`) covers the person MCP server + secret and model-proposed
  paths (auto → catalog/call, pending → grant → call, reject/revoke, session vs shared, no-toolhost), offline with
  a scripted model and loopback services.
- **CI packaging and release.** `.github/workflows/ci.yml`'s `packaging` job builds and smokes both dev images
  (`limes-toolhost:dev` runs a fixture through `run`; `limes:code-moonbit` runs `limes-forge build` +
  `limes-forge test`); the dev container has no runtime, so CI validates them. `release.yml` now builds and
  smokes the toolhost image in `verify` (a `tool-hello` fixture runs through it), carries
  `limes-toolhost-musl` in `artifacts`, and publishes `ghcr.io/xudaotutou/limes-toolhost` in `publish`; the
  `limes:code-moonbit` builder stays CI-only, so its check relies on main CI at the same commit (see
  [CI and release workflows](#ci-and-release-workflows)).

## UI and CSS development

The browser UI is the `ui/` MoonBit module (`preferred_target = "js"`), compiled with luna to one ES module plus
the static page shell (`ui/site/index.html`). `ui/src/main.mbt` owns app state and shell wiring, mounted **once**
(`mount_app` → one `render_to`); every later update is fine-grained through the shared reactive components in
`ui/src/components.mbt` (`for_each`/`index_each`/`show`/`text_dyn`/`attr_dynamic*`), with no root whole-page
`render_to`. `ui/src/proposals.mbt` is the person **Proposals** view, `ui/src/registries.mbt` the ADR 0035
**Providers / MCP / Skills / Toolhost** views plus **Secrets**, the shared provider/MCP credential modes and
the session provider control, and `ui/src/retention.mbt` the **Retention** view; `ui/src/files.mbt` is the
file/Projects view; P2 adds **Open a folder…** (New session) and **Save to folder…** (Files view) panels:
`ui/src/bridge.mbt` holds the bridge client and panels, wired in `main.mbt`/`files.mbt`, with styles in
`ui/src/bridge_styles.mbt` (included in `luna_styles()`/`luna_css()`), so `ui/site/index.html` stays the
base/token layer. js helpers are whitebox-tested in `ui/src/*_wbtest.mbt`; wire coverage is
`ui/test/wire.test.mjs`. `just ui` builds `build/ui/app.js` and copies `ui/site/index.html` to
`build/ui/index.html`; `just ui-check` type-checks and `just ui-test` runs the jsdom wire test
(`bun ui/test/wire.test.mjs`) after the build.

**CSS architecture (v0.19.3).** Every view is on the **Luna CSS Style API** (v0.19.2 Proposals pilot).
`ui/site/index.html` is a **1,831 B** base/token layer only: `:root` design tokens + `color-scheme`, the element
reset (`*`, `html`/`body`, form controls, `ul`), `#app` viewport height and generic `:focus-visible`/`::selection`
— 11 selectors / 39 declarations, no view selector, `@media` or keyframe. The views' **260 top-level immutable
`@css.Style` values** and **251 class helpers** (v0.19.3: 225 / 199; P2 adds 24 / 27 in `bridge_styles.mbt`;
ADR 0035 adds 11 / 25 in `registries_styles.mbt`) live in `styles.mbt` (917 lines: shared primitives, Proposals,
`luna_styles()`/`luna_css()`/`install_luna_styles()`), `shell_styles.mbt` (1,354 lines: page layout, auth,
sidebar/New, detail, timeline, failure/subtasks, composer/say, Tools), `files_styles.mbt` (1,389 lines:
attachments, Files, human files, git, Projects/project form), — since v0.20.0 — `bridge_styles.mbt` (447 lines;
the P2 **Open a folder…** summary and **Save to folder…** panels, 24 styles / 27 class helpers) and — since
v0.21.0 — `registries_styles.mbt` (284 lines; the Providers/MCP/Skills/Toolhost and Secrets views, 11 styles /
25 helpers; Retention reuses shared styles), all included in `luna_styles()` so the base-only `index.html` stays
byte-identical. The generated `#luna-css` sheet at v0.21.2 is **8,678 B** /
**291 atomic selector rules** (260 plain + 31 pseudo/state atoms) / **22 media blocks**. Helpers keep marker
classes first and append generated atomic classes;
state/attribute variants use `.when`; hover, focus-visible, disabled, placeholder and media queries stay in the
Style API; descendant and compound rules become per-element atoms. `luna_css()` resolves
`@css.stylesheet(luna_styles())` over all styles and `install_luna_styles()` injects `<style id="luna-css">` once
before first render, after the base block. There is no legacy registry, `with_vars`, inline style, `files_css()` or
`files-styles` runtime injection. `ui/src/moon.pkg` imports `mizchi/luna/x/css`; the pinned `mizchi/luna@0.26.2`
supports the typed Style API. **Mapping:** 271 unique old declarations / 252 old rule blocks → 239 in the generated
sheet + 39 in the base layer (7 overlap, 0 unaccounted); 245 old selectors mapped (v0.19.3). At v0.19.3 the
generated `#luna-css` was **8,219 B** (276 atomic selector rules; 19 media blocks: 11 at 900px, 8 at 520px);
v0.20.0 adds the P2 panel rules in `bridge_styles.mbt` and measures **8,625 B** (+406 B), **290 atomic selector
rules** (+14, counting `._hash` incl. `:hover`/`:focus-visible`/`:disabled` and media atoms; 258 plain base `{`
rules) and **22 media blocks** (+3: P2 520px action-fill flex, save-panel-actions width+margin, save-actions
width). **Tests:** `styles_wbtest.mbt`, `styles_migration_wbtest.mbt` (still 6 tests; old-declaration manifest,
helper→atom wiring, 28 P2 helper cases, purity), and `bridge_wbtest.mbt` (+11 tests) cover the CSS; `ui/test/wire.test.mjs`
(**1,593** assertions) asserts the base layer, wired atoms per view, fake-bridge flows, the ADR 0035
registry views, Proposals, Tools artifacts, Files and Projects, the session shell/auth/new
form/human files (including fine-grained in-place update assertions), shared reactive
components (`ui/src/components.mbt`), Secrets/Retention and provider-gap controls, and one
unchanged `#luna-css`; totals **111** js tests / **1,593** wire assertions (v0.20.0: 84 / 1,297). The whole page is mounted once and updates
fine-grained (`for_each`/`index_each`/`show`/`text_dyn`/`attr_dynamic*`); there is no root
whole-page `render_to`. Architecture/migration:
[ui/README.md](../ui/README.md#css-architecture-v0193). **Bundle tradeoff:** `build/ui/app.js` is
**1,767,609 B** on main after v0.21.2 (v0.21.2 tag: 1,746,880 B; 1,423,796 B at
v0.20.0 (+175,059 B over v0.19.3's 1,248,737 B; v0.19.3 was +138,762 B over v0.19.2 and +257,304 B over v0.19.1)
while `index.html` stays the 1,831 B base layer; follow-ups/measurements:
[v0.19.3](releases/v0.19.3.md#tradeoffs-and-measurements), [v0.20.0](releases/v0.20.0.md#verification) release
notes.

## CI and release workflows

**Tags run only `release.yml`.** `ci.yml` triggers on `main` pushes, pull requests and manual dispatches;
`release.yml` triggers on `main`, `v*` tags and dispatch (with a `push` input, default true). Nothing publishes
until release `verify`, `artifacts` and `integration` have all passed.

**CI jobs (parallel).**

| job | what it runs |
|---|---|
| `test` | build (`just kernel && just host && just gateway && just gateway-musl`), `just bindings`, `just moon-check`, `just moon-test`, console smoke + golden, full `just check`, optional edge suite, Node launcher suite, `just check-imports` |
| `ui` | `just ui-check`, `just ui`, Bun 1.4.5 + jsdom 26.1.0 setup and `just ui-test` (the bundle + wire test) |
| `integration` | `just kernel`, `cargo test --release -p limes --test concurrency`, `--test provider_conformance` (shares the `test` rust-cache via `shared-key: test`) |
| `packaging` | dev images (`limes-toolhost:dev`, `limes:code-moonbit`) + smokes; `limes:dev` and both console variants once (`just console-images`); local-slim/K8s-full assertions; `just console-container-test` with `REQUIRE=1` |

**Release jobs.**

| job | what it runs |
|---|---|
| `verify` | full offline suite (`just check`, with bubblewrap installed so the local-sandbox checks run), console smoke + golden, toolhost image build + `tool-hello` fixture smoke |
| `artifacts` | Rust musl binaries in parallel with the MoonBit chain (`kernel`, `gateway-musl`, `ui`, `console-musl`, `toolhost-musl`), artifact checks, Bun + jsdom 26.1.0 setup and `just ui-test`; uploads `image-artifacts` |
| `integration` | Rust `concurrency` + `provider_conformance`, `just edge-test`, Node launcher suite |
| `publish` | `needs: [artifacts, verify, integration]`; installs `just`, downloads artifacts and restores exec bits, rebuilds the `:release` runtime/console/toolhost images from the GHA cache, runs the baseline image smokes plus `just console-container-test` against `:release`, then logs in, pushes, attests and writes the summary |

**Coverage map.** Per-suite coverage is in [verification](verification.md#ci-and-release-jobs). **P2 additions:**
`bridge-test` is in `just check` (CI `test` + release `verify`); the Node bridge/launcher suite runs in CI `test` +
release `integration`; container smoke `host_bridge` assertions run in CI `packaging` + release `publish`.
**Main/PR CI only:** the `limes:code-moonbit` builder image, the slim console variant and `just bindings`; a tag relies on main
CI at the same commit. The toolhost image is published by `release.yml` (the `limes-toolhost:dev` build stays
CI `packaging`). `just console-container-test` honours `CONSOLE_BIN`, `CONSOLE_IMAGE`, `SESSION_IMAGE` and
`LIMES_TOOLHOST_IMAGE` (defaults unchanged); release points it at `:release`.

**Local dispatch guidance.** Before a tag, use branch dispatches: `gh workflow run ci.yml --ref <branch>` and
`gh workflow run release.yml --ref <branch> -f push=false` (build/test only; `push=false` does not publish);
`gh run list`/`gh run watch` follow. `push` defaults to true on dispatch and is ignored by
`verify`/`artifacts`/`integration`; `publish` runs only after the other three. Timings measured on the final
v0.19.3 branch dispatch and release runs (CI 50988068014 / release 50988072082; full table in
[verification](verification.md)): CI `test` **~10m54** (654 s; was 19m07) on the branch and 14m10 on the slower
main runner, `ui` ~1m53, `integration` ~3m24, `packaging` ~7m17 (was 428 s); release `verify` ~9m32 (572 s),
`artifacts` ~5m27 (327 s), `integration` ~3m53 (233 s), `publish` 62 s without a push and ~1m47 on a tag (was part
of the 1088 s single job); release wall ~10m34–10m58 (was 18m08). The final main/tag run gates a release; dispatch
numbers are measurements, not a claimed tag result.

**Branch/tag protection.** Required-check contexts change: `ci` no longer runs on tags, and the release job names
are now `verify`, `artifacts`, `integration`, `publish` (CI: `test`, `ui`, `integration`, `packaging`). Update
branch/tag protection or ruleset required checks before tagging.

**Validation findings (v0.19.3).** `publish` lacked `just` (only it runs `just console-container-test`); commit
`38ef57e` adds it. The Rust `two_sessions_overlap_instead_of_queueing` test flaked once at 3.26 s against its old
2.6 s ceiling; commit `1dffbb3` uses 2.5 s commands and a 4.5 s ceiling (queued >5 s, overlapping ~3.1–3.3 s
locally). Full tables: [v0.19.3 release notes](releases/v0.19.3.md).

## Layout

```
kernel/wit-agent/world.wit        the agent contract (imports + run/prompt/version)
kernel/wit/world.wit              the pure kernel contract, for the test fixture
kernel/loop/loop.mbt              the agent loop, in the guest (async), parameterised by a Profile;
                                  reads the `execute-stream` chunks and drops early on a pattern
kernel/agent/agent.mbt             the `minimal` harness: an entry package over the loop
kernel/harnesses/plan/plan.mbt     the `plan` harness: the same loop, a different policy
kernel/src/protocol.mbt           typed action compilation and validation (exec stop_on/hang_s/stream)
kernel/src/prompt.mbt             everything the model sees, ~450 words
kernel/gen-agent/, kernel/gen-agent-plan/, kernel/gen/
                                  wit-bindgen output (committed; just bindings re-applies)
crates/host/src/main.rs            the CLI entry point
crates/host/src/cli.rs             run (--session / --resume [task] factual briefing + optional
                                   new task) / sessions / show / watch / say / stop / ship /
                                   adopt / doctor
crates/host/src/journal.rs         the host-owned hash-chained journal, verified checkpoint,
                                   recovery briefing and `limes journal --summary` read model
crates/host/src/agent_host.rs      the imports: process, batch, stop-on/hang, streaming, live
                                   command log, disk, HTTP, meter
crates/host/src/tasks.rs           background tasks and sub-agents, one driver thread per tree
crates/host/src/llm.rs             provider shapes, retries, error codes, context discovery
crates/host/src/exec_log.rs        the chained record of every command the host started
crates/host/src/budget.rs          one spend ceiling for a whole session tree
crates/host/src/reaper.rs          subreaper: adopt, sweep and reap what a command left behind
crates/host/src/workspace.rs       the disposable workspace: copy in, diff out
crates/host/src/kernel_host.rs     drives the kernel test fixture
crates/host/src/sessions.rs        session layout, meta.json, the per-session flock
crates/host/tests/concurrency.rs   regression: sessions overlap, one owner per session
crates/session/                    the Rust session reader (CLI + limes watch)
console/src/                       executable + Linux host setup/start/down bootstrap + serve (CLI: cli.mbt);
                                   P2 local host bridge (`bridge.mbt`: loopback protocol, walker/hash,
                                   picker, grants, `bridge` command) and bridge start/down lifecycle
console/server/                    the only MoonBack importer: routes, middleware, static, bodies,
                                   session-file handlers (`files.mbt`: upload streaming, workspace,
                                   sources, diff, artifacts, P1a `/human-files`, `/api/host`; reads
                                   from launcher/repo/durable/session), P1b `/api/projects`, `/export/patch`, `/push`,
                                   the model-facing `/mcp` control endpoint and `/api/tool-proposals`
                                   (Phase 1 tool sedimentation), ADR 0035 person APIs
                                   (`registries.mbt`: providers, MCP servers, secrets, skills,
                                   toolhost; writes through `console/repo` /
                                   `console/durable/{secrets,tools}.mbt` /
                                   `console/launcher/{skills,toolhost}.mbt`), DB record →
                                   core record mapping (`mcp_registry.mbt`) and the repository-backed
                                   audit sink (`audit.mbt`); durable-facts route
                                   (`durable_facts.mbt`: GET-only `/api/sessions/{id}/journal`);
                                   composition root (`build_state` installs the audit sink, the
                                   durable MCP catalog sink and the durable secret read port);
                                   retention handlers use `@durable` and spend quota composes
                                   `@durable.read_usage_ledger` + `@core.sum_spend_text`; outbox
                                   facts/reconciler (`outbox.mbt`: `GET,HEAD /api/outbox`,
                                   `POST /api/outbox/reconcile` handling `refresh_mcp_catalogs` and
                                   `sync_tool_active`, startup report; no background loop or
                                   automatic reconciler, no audit row, no model route; startup explicit
                                   boundaries sync active dirs before the lazy toolhost rule and may
                                   resolve open rows) and explicit-boundary catalog materialization +
                                   active-dir sync/DB-first revoke (`mcp_registry.mbt`:
                                   `load_active_tool_specs`/`sync_tool_active_dirs`/
                                   `refresh_tool_active_dirs` + the process-local `tool_active_lock`;
                                   `tool_control.mbt` reads candidates through durable, acquires the
                                   lock before the status check for grant/auto/revoke, holds it
                                   across commit + sync, rolls a failed DB activation back from the
                                   DB active set, and revokes DB-first; the reconciler sync group
                                   and startup refresh take the same lock); no direct `@db` (calls `console/repo`)
console/core/                      config (incl. person label, secret store and tool env), ids,
                                   token authentication, console audit (25 actions, through the
                                   composition-installed `ConsoleAuditSink` port — no `console/db`
                                   import and no `@fs` I/O in production), pure quota sum
                                   (`sum_spend`/`sum_spend_text`), pure `secret_id_is_valid`,
                                   `McpCatalogSink` and `SecretReadPort` ports (installed by
                                   `console/server`), core `ProviderRecord`/`McpServerRecord`/
                                   `ActiveToolRecord` + MCP control/effective catalog helpers
                                   (`limes_control`, per-session catalogs), and LLM provider
                                   registry/lease over core records + the secret store; the file
                                   adapters (retention, usage-ledger read, catalog writes, the full
                                   secret store and the tool artifact store) live in `console/durable`
console/launcher/                  socket launcher (Engine API; Kiri/Docker/Podman profiles, soft stop),
                                   person-triggered continuation (`continue_session` → `--resume`),
                                   legacy host-CLI profiles, K8s Pods, launch records (via `console/repo`,
                                   no direct `@db`), probes; the remaining session file store (`files.mbt`:
                                   uploads, sources, workspace, snapshot blobs, artifacts, `FileLimits` —
                                   still here, remaining Phase 2 work), P1a human files
                                   (`human_files.mbt`), the declared-manifest reader
                                   (`artifact_manifest.mbt`: `outputs/artifacts.json`), P1b Git
                                   clone/push/token/project materialization (`git.mbt`), Git-imported
                                   skills (`skills.mbt`) and the managed local `limes-toolhost` container
                                   (`toolhost.mbt`: tools/state rw at `/state`, `LIMES_TOOLHOST_STATE`,
                                   launcher-user/keep-id rules). The Phase 1 tool artifact store and the
                                   console secret store moved to `console/durable` in wave 5; launcher
                                   keeps no secret-store/tool-artifact module and imports durable only
                                   for tests
console/db/                        SQLite adapter: SQLite through
                                   `moonbit-community/sqlite3@0.2.5` (SQLite 3.49.1, native+wasm;
                                   transitive `moonbitlang/async`, declared 0.22.7 and resolved
                                   0.22.11), schema v1–v7 + migrations, legacy importer,
                                   launches/audit/file-facts/human_files/projects/Git-source APIs, the
                                   tool/build/grant/control-event APIs (`tools.mbt`), the ADR 0035
                                   registry APIs (`registry.mbt`: providers, MCP servers, skills,
                                   secret metadata, toolhost) and the schema-v7 outbox
                                   (`outbox.mbt`: same-transaction enqueue for six MCP/tool/toolhost
                                   facts — four one-row refresh mutations and `activate_tool`/
                                   `revoke_tool` two-row catalog+tool-active enqueues; list/filter/count/
                                   mark, bounded factual `last_error`), plus
                                   the thin `ffi.mbt` helper (libc
                                   `chmod`/`rename` externs only; no C files or hand-written SQLite
                                   bindings); only package that calls SQLite; statically linked;
                                   ADR 0032/ADR 0033/ADR 0035
console/repo/                      ADR 0037 Phase 3 repository layer: `files.mbt`
                                   (`SourceRecord`/`ArtifactRecord`), `human_files.mbt`
                                   (`HumanFileRecord`), `git.mbt`, `projects.mbt` (`ProjectRecord`),
                                   `records.mbt` (launch JSON), `audit.mbt`
                                   (`AuditEventRecord`/`AuditPageRecord`, `audit_sink()`),
                                   `registry.mbt` (`ProviderEntry`/`McpServerEntry`/`SecretRecord`/
                                   `ToolhostRecord`), `skills.mbt` (`SkillRecord`), `tools.mbt`
                                   (`ToolRecord`/`ToolBuildRecord`/`GrantRecord`/
                                   `ControlEventRecord`), `discovery.mbt`, `loaders.mbt`,
                                   `outbox.mbt` (`OutboxEntry`/`OutboxCounts`, read/mark/count use
                                   cases + `refresh_mcp_catalogs`/`mcp/catalogs` and
                                   `sync_tool_active`/`tools/active` constants; no
                                   public enqueue API), marker `repo.mbt`; domain-oriented
                                   persistence functions over `console/db`; `audit_sink()` backs
                                   core's audit port; `outbox_wbtest.mbt` covers the outbox use cases
                                   (3 tests — repo now has its own tests); row mapping and use-case
                                   transactions here; no task policy, no filesystem writes/spawn/
                                   network/secrets (only persistence guards + outbox read/mark)
console/durable/                   ADR 0037 Phase 2 read model + Phase 3/5/6 file adapters
                                   (42 tests): `sha256.mbt`/`journal.mbt` read-only host facts over
                                   `<home>/sessions/<id>/{journal.jsonl,checkpoints/latest.json,
                                   memory/transcript.json}` — tolerant parse, hash-chain and
                                   checkpoint verification, summary/unknown/waits, 200-event bound
                                   (summary/checkpoint over all), warnings; no writes/repair/replay/
                                   advice; serves `GET /api/sessions/{id}/journal`; `retention.mbt`
                                   (moved ephemeral-only sweep; `EPHEMERAL_DIR`/`cutoff_for`/
                                   `candidates`/`prune`/`log_report`/`run_periodically`/`now_seconds`/
                                   `utf8_byte_compare`), `usage_ledger.mbt` (`read_usage_ledger`,
                                   Rust-style errors, missing = empty), `mcp_catalog.mbt`
                                   (`<home>/mcp` catalogs + raw candidate list through
                                   `mcp_catalog_sink()`; outbox-backed from wave 4 — the server
                                   materializes when the effective signature changed or an open
                                   outbox row exists and its reconciler retries those projections),
                                   `secrets.mbt` (the sole console secret store: wave-3 read/health
                                   plus wave-5 `is_secret_id`/`secret_write`/`secret_delete` through
                                   `@afs`/`x/fs`), and `tools.mbt` (wave-5 model-proposed tool
                                   artifact store: manifest validation + candidates/active through
                                   `@afs`; `tool_id_prefix`/`tool_candidate_dir`/`tool_active_dir`/
                                   `tools_active_nonempty`/`read_tool_proposal`/`store_tool_candidate`/
                                   `materialize_active_tool`/`remove_active_tool`; wave 6 adds
                                   `ToolActiveSpec`, validated `read_tool_candidate_artifact` and full
                                   idempotent `sync_active_tools` for the derived active-dir projection,
                                   including the candidate-manifest-name requirement);
                                   imports no core or
                                   repo, no DB, spawns nothing in production (`async/process` and the
                                   launcher→durable import are test-only); the **remaining main file
                                   store is still pending** (`files.mbt`/`human_files.mbt`/`git.mbt`/
                                   `skills.mbt` in `console/launcher`)
console/session/                   MoonBit read model for the session directory (the host owns the
                                   record; journal/checkpoint facts are read by `console/durable`)
console/tests/                     black-box contract harness, fake runtimes, golden store (P1a
                                   human files/declared manifest, P1b Git/Projects/push/patch and
                                   P2 host bridge are covered by package/UI/smoke tests, not the
                                   43 golden cases)
tools/limes-launcher/              Windows/Kiri host entry (Node, standard library only): `up`/`down`/
                                   `status`, `bridge` child (`lib/bridge.mjs`), detached bridge
                                   lifecycle/state file, PowerShell `FolderBrowserDialog` picker
                                   (injectable/override), `test/*.test.mjs`
edge/                              optional MoonBit ASGI edge: OpenAI/Anthropic, ACP, A2A, skills
ui/                                 the browser UI: MoonBit + luna, one static ES module; the
                                    person Proposals view is `ui/src/proposals.mbt` (helpers in
                                    `proposals_wbtest.mbt`; wire coverage in `ui/test/wire.test.mjs`);
                                    ADR 0035 Providers/MCP/Skills/Toolhost/Secrets views and the
                                    session provider control are `ui/src/registries.mbt`
                                    (+ `registries_styles.mbt`; helpers in `registries_wbtest.mbt`);
                                    Retention is `ui/src/retention.mbt`; the shared fine-grained
                                    components are `ui/src/components.mbt`; P2 Open a folder / Save to folder
                                    views + bridge client in `ui/src/bridge.mbt` (helpers in
                                    `bridge_wbtest.mbt`; fake-bridge wire coverage); CSS:
                                    base/token layer only in `ui/site/index.html` (1,831 B) plus
                                    every view on the Luna CSS Style API in `ui/src/styles.mbt`
                                    (shared + Proposals), `shell_styles.mbt`, `files_styles.mbt`,
                                    `bridge_styles.mbt` and `registries_styles.mbt`
                                    (`styles_wbtest.mbt`, `styles_migration_wbtest.mbt`), with
                                    `mizchi/luna/x/css` imported in `ui/src/moon.pkg`
crates/mcp/                         limes-mcp: JSON-RPC through the gateway, no credential here
crates/audit/                       limes-audit: verify, summarize, export, seal a chained file
crates/tool-contract/               tool manifest/digest/policy contract + shared validators
crates/toolhost/                    limes-toolhost: serve (manifest mode or --tools-dir directory
                                    mode, per-tool /mcp/<name>, hot reload)/run/register a verified
                                    tool artifact (no DB, compiler or credential; shells out to
                                    moonrun); durable idempotency facts in LIMES_TOOLHOST_STATE
                                    (the console-managed container uses /state/idempotency.json on
                                    <home>/tools/state), started/finished only, never auto-retried
forge/                              limes-forge (MoonBit): build/test/inspect a tool artifact
gateway/moon.mod                  the gateway module (`preferred_target = "native"`)
gateway/src/main.mbt              the credential gateway (MoonBit native): forwards model
                                  calls, injects a console lease or legacy key
gateway/README.md                 the two gateway artifacts, TLS/dlopen constraints, HTTPS smoke
gateway/tests/tls_smoke.sh        offline HTTPS loopback smoke (`just gateway-tls-test`, just check)
build/components/                 the harness components (and their core wasm)
build/fixtures/                   the kernel component, built but never shipped
build/gateway/                    both gateway artifacts: host glibc (`just gateway`) and musl
                                  (`just gateway-musl`)
build/console/                    the MoonBit console binary (`just moon-console`)
build/edge/                       the optional edge binary (`just edge`)
build/ui/                         the console's static UI bundle (`just ui`)
build/forge/                      limes-forge (`just forge`, `just forge-static`)
build/toolhost/                   limes-toolhost (`just toolhost`, `just toolhost-musl`)
tests/                            offline checks + mock OpenAI endpoint and mock provider;
                                  `tool_artifact_tests.sh` and `tool_loop_tests.sh` cover the
                                  tool plane (the latter runs in `just check`); P2
                                  `host_bridge_tests.sh` (`just bridge-test`, in `just check`)
                                  drives the built Linux bridge binary with a scripted picker
scripts/                          source gates and doc checks called by `just check`:
                                  `check_imports.sh`, `check-console-security.sh`,
                                  `check-console-layers.sh` (ADR 0037 layer gate), `check-names.sh`,
                                  `check-docs.sh` + `check-doc-anchors.py`, `check-deploy-state.sh`
deploy/                           Compose, Kubernetes, the console, and the ephemeral override
deploy/container/Containerfile    Alpine + static limes + dynamic-musl gateway + libssl3 +
                                  mcp + audit + components
deploy/container/Containerfile.console
                                  runtime image: static MoonBit console + build/ui + kubectl
deploy/container/Containerfile.console-image
                                  builds the static MoonBit console in a builder stage
deploy/container/Containerfile.code-moonbit
                                  builder image: Debian bookworm + MoonBit + limes-forge +
                                  limes-toolhost; copies the host glibc gateway artifact
deploy/container/Containerfile.toolhost
                                  dedicated toolhost image: static limes-toolhost + moonrun,
                                  no compiler, no key, user 1000:1000; dev tag
                                  limes-toolhost:dev, released as
                                  ghcr.io/xudaotutou/limes-toolhost; managed locally by the console
deploy/container/Containerfile.toolbox  the shipped image + jj, deliberately no git:
                                        manual only, never in a release (ADR 0007)
deploy/container/entry.sh         waits for the gateway when keyless, then execs limes
deploy/container/run.sh           hardened two-container run: agent + credential sidecar
skills/jj/SKILL.md                the model's jj instructions: local only, no git, no remote
bench/                            deterministic tasks, two timeout arms, a four-harness
                                  comparison, the three harness arms, and the numbers in
                                  docs/benchmarks.md
```

## Licence

The project is Apache-2.0, not MIT: `LICENSE` is the licence text and `NOTICE` carries attribution and bundled
third-party licences. Vendored `kernel/async-core` keeps its own Apache-2.0 copy and per-file headers; wasmtime
embedded in `limes` is Apache-2.0 with the LLVM exception; `NOTICE` names both.
