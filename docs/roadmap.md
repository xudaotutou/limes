# Roadmap

Done, in the order it happened: one entry per release or design change, saying what changed the
shape of the project and linking the document that argues it. The prototypes before the first tag are not
in here; [ADR 0001](adr/0001-kernel-boundary.md) and [ADR 0002](adr/0002-rust-host.md) record what
they settled. Current track and next come first, then release history, then refused/deferred work.
## On this page
- **Current position:** [What is next](#what-is-next) — v0.21.2 (MCP Discover tools, on the
  person-console registries) shipped 2026-12-24; **post-release on main** (2026-12-25) adds
  schema-v6 audit detail/API, the K8s secret store + lease-only provider wiring, Proposals
  alerts and secret-file health; **storage layers** (2026-12-27/28) land ADR 0037 Phases 1–3,
  the Phase 4 first slice (schema-v7 outbox + MCP-catalog reconciler), the Phase 2a
  file-store slice (console secret store + tool artifact store move to `console/durable`),
  Phase 4b (tool active-directory outbox + DB-first revoke) and the **agent bash basics
  closure** (2026-12-28: prompt/host agree on fresh shells, closed stdin, timeout/output
  markers, contained shell/agent task workdirs, `$LIMES_WORKDIR`, readable task logs and
  bwrap workdir/session guardrails; residual closure adds strict unsupported-field rejection
  including mixed background/foreground batches, non-spawn task `workdir` and `done` extras,
  watch fields refused by presence, a local-only background-task timeout log marker with no
  marker on an explicit cancel, a POSIX absolute-only remote workdir, a single finished `task
  all` log line, and the requested `workdir` in the journal with the resolved directory
  qualified to local `exec_log`/agent child command facts; the nested-bwrap follow-up hides a
  nested `LIMES_HOME` with a fresh tmpfs — whole home when strictly inside the workdir — and
  adds the rejected-workdir agent-session and nested-layout assertions; the home==workdir
  private-state-hiding follow-up hides the private home trees with tmpfs and existing
  `console.db*`/`host-bridge.json` with a read-only `/dev/null` bind, while the model's own
  workdir files stay visible (residual: a model entry named like a private tree/file is treated
  as host state and hidden; keep `LIMES_WORKDIR` separate from `LIMES_HOME`); the
  Freehand-alignment follow-up makes the prompt and wire
  errors factual — capabilities/bounds/facts, no workflow advice such as "send two replies",
  "combine them in one line" or "set timeout_s to the time it deserves" — appends markers
  without blank lines, and adds `task all` paths for finished agent, running and cancelled
  tasks and all-background batches; the timeout-fact follow-up records a local task timeout as
  `"timed_out": true` in the task ledger and journal `task.finished` (absent on cancel/person
  stop) while the WIT state stays `Cancelled` and the model still sees only its log marker —
  the ledger/journal facts are host/person facts, with no auto-retry/auto-cancel decision; and
  the agent-kernel Freehand-alignment (memory/overflow) follow-up keeps the transcript untouched
  on provider `context-overflow` (one bounded request view + factual note; a second overflow
  fails with the typed error, keeps memory and makes no third request; no compactor/summariser),
  aligns the loop's `[harness]` notes, and corrects the protocol unknown-action message to
  `exec, task or done` (legacy `job`/`subagent` aliases still accepted), with the LLM suite
  **21→23** and new overflow labels; see
  [architecture — Agent shell contract](architecture.md#agent-shell-contract) and
  [Freehand check (agent loop)](architecture.md#freehand-check-agent-loop)).
  Next track: security and
  evidence, with K8s toolhost/skills as the explicit follow-up.
  [Deferred, adopt later](#deferred-adopt-later) lists trigger-gated work.
- **Release history (oldest first):**
  [v0.6.0](#v060--one-runtime-and-async-imports) → [v0.16.0](#v0160--the-harness-is-a-choice-and-the-budget-is-the-trees) →
  pre-v0.18: [five imports](#the-contract-regrouped-five-imports-wit-020) ·
  [reopened sandbox](#reopened-the-command-runs-in-the-agents-container-until-a-deployment-opts-in) ·
  [unified deployment](#unified-deployment-a-containerized-console-and-the-socket-launcher-2026-12-20) ·
  [session file I/O](#session-file-io-sources-workspace-artifacts-2026-12-21) ·
  [SQLite](#sqlite-wal-control-plane-store-phase-1-consoledb-2026-12-21) ·
  [P1a](#human-files-declared-artifacts-and-schema-v2-p1a-2026-12-21) ·
  [P1b](#git-sources-projects-patch-export-and-push-p1b-2026-12-21) → [v0.18.0](#v0180--session-file-io-the-sqlite-control-plane-and-gitprojects) ·
  [v0.19.0](#v0190--model-proposed-tool-sedimentation-phase-1) · [v0.19.1](#v0191--tool-approvals-ui) ·
  [v0.19.2](#v0192--frontend-luna-css-style-api-pilot-and-static-styles) ·
  [v0.19.3](#v0193--faster-cirelease--all-views-on-luna-css) · [v0.20.0](#v0200--local-host-bridge-p2) ·
  [v0.21.0](#v0210--person-not-operator-console-managed-registries-secrets-skills-and-toolhost) ·
  [v0.21.1](#v0211--person-flow-closure-patch) · [v0.21.2](#v0212--mcp-tool-discovery) ·
  [post-v0.21.2 on main](#post-v0212-on-main--audit-detail-k8s-secrets-proposals-alerts-and-secret-health) ·
  [storage layers](#storage-layers-durable-facts-and-the-sqlite-control-plane-2026-12-27).
- **Other tracks:** [Loops: implemented and next](#loops-implemented-and-next) ·
  [Deliberately not built](#deliberately-not-built).
## What is next
**Current position (post-v0.21.2 on main, 2026-12-25).** The **person/console-managed registries release
shipped** ([v0.21.0](#v0210--person-not-operator-console-managed-registries-secrets-skills-and-toolhost);
[ADR 0035](adr/0035-person-console-registries-and-toolhost.md)), the closed-loop patch
[v0.21.1](#v0211--person-flow-closure-patch) added the pre-launch provider choice and audit
fixes, and [v0.21.2](#v0212--mcp-tool-discovery) adds explicit **MCP Discover tools**
(`initialize` → `tools/list`, JSON/SSE, paginated, saved to the server row): one principal
(`LIMES_PERSON_LABEL`, default `person`; no operator role), `console.db` **schema v7** with
providers, MCP servers, skills, secret metadata and the toolhost singleton (v7 adds the
transactional outbox for two derived projections — MCP catalogs and tool active dirs), a console-owned
secret store (values outside the DB; DB refs only), write-only secrets, Git-imported skills
mounted at `/skills`, and a console-managed local `limes-toolhost` from the dedicated
`ghcr.io/xudaotutou/limes-toolhost` image. The old operator-role files/envs
(`LIMES_PROVIDER_CONFIG_FILE`/`LIMES_PROVIDER_SECRETS_DIR`, `LIMES_MCP_CONFIG_FILE`/
`LIMES_MCP_SECRETS_DIR`, `provider.key` setup, local skills ConfigMap path,
`LIMES_CONSOLE_TOKEN_USER`) are deleted without migration. **Post-release on main** added
schema-v6 audit target detail + `GET,HEAD /api/audit` (with failure/default/override details),
the K8s `limes-console-secrets` PVC + lease-only provider wiring + secret-store init container,
the Proposals pending badge and toolhost refresh on open/Refresh/actions, secret-file health
(`credential_health`/`available`/`problem`) with one shared read validation, and the Skills
lifecycle (enable/disable, prefilled update, rollback-safe multi-skill import, staged atomic
delete). **Storage layers (2026-12-27, [ADR 0037](adr/0037-durable-and-sqlite-layers.md)):**
Phase 1 makes console continuation use the host's explicit `--resume` briefing, gives the
managed toolhost a durable `<home>/tools/state` mount/env, takes `console/core` off `console/db`
(domain records + audit sink port) and adds the `scripts/check-console-layers.sh` gate; the
same-day wave-2 closure adds the `console/durable` read model + `GET /api/sessions/{id}/journal`
(facts only, no UI, no decisions) and the `console/repo` repository layer, driving
server/launcher direct `@db` to **0/0** (was 131/28; `@db` only in `console/db` and `console/repo`).
**Wave 3** closes core's filesystem access: production `console/core` is filesystem-free and
keeps policy/validation/records behind three composition-installed ports, while `console/durable`
owns the file adapters — retention (`ephemeral/` only), usage-ledger read, derived MCP catalog
writes and secret read/health (write/delete was still in `console/launcher` until wave 5); the
layer gate is now **7 `ok`** lines / **94** production files and the security gate allows durable
writes only in `console/durable/{retention,mcp_catalog,secrets,tools}.mbt` (scans `@fs.` and
`@afs.`). **Wave 4** adds the **Phase 4 first vertical slice**: schema **v7** with
the transactional `outbox` table, same-transaction enqueue for six MCP/tool/toolhost facts, an
explicit boundary that repairs a deleted/stale catalog, and the person-triggered
`GET,HEAD /api/outbox` facts + `POST /api/outbox/reconcile` reconciler for **derived MCP catalog
projections**; a fresh home records one `toolhost` row marked done at startup, and startup is
an existing explicit boundary that materializes the catalogs and may resolve open refresh rows,
then warns about remaining pending/failed rows (no background loop, no automatic reconciler, no
UI, rows never pruned). **Wave 5 — Phase 2a (2026-12-28)** moves the **console secret store**
(read/health + write/delete, `console/durable/secrets.mbt`; sole production secret-value
reader/writer) and the **tool artifact store** (manifest validation + candidates/active,
`console/durable/tools.mbt`) out of `console/launcher`; server calls `@durable`; 10 tests move
with the modules (launcher **146**, durable **37**; MoonBit **831** unchanged at wave 5; the
later Windows-safe test port adds 2 launcher skill-symlink tests → launcher 148 / MoonBit 833); the toolhost stays
runtime and reads `active/` read-only; at wave 5 active dirs were still explicit-boundary, not outbox-backed;
no schema/API/route/audit/WIT change. **Wave 6 — Phase 4b (2026-12-28)** adds the second outbox-backed
projection: tool active dirs (`sync_tool_active`, target `tools/active`; schema stays **v7**, no
table/index/migration change). `activate_tool`/`revoke_tool` enqueue **two rows each in one
transaction** (`refresh_mcp_catalogs` first, then `sync_tool_active`; failure of either rolls the
fact and both rows back); the other four mutations keep one refresh row. `console/durable/tools.mbt`
adds validated candidate read (`read_tool_candidate_artifact`; operator grant no longer reads
candidates directly in the server) and full idempotent active-dir sync (`sync_active_tools`:
requires each candidate manifest `name` to equal the desired active name — mismatch is a per-tool
error with last-good preserved and others proceeding; removes stale/orphan/hidden entries first,
materializes desired tools atomically, joins per-tool failures, preserves last-good dirs, refuses
symlinked roots, empty specs create no dirs, candidates never deleted). **Concurrency (P1 fix):** the
package-level process-local `@async.Mutex` `tool_active_lock` in `console/server/mcp_registry.mbt`
serializes the DB commit, candidate/pre-materialize, active-dir sync and `sync_tool_active` marks
across person grant, auto `propose_and_activate`, revoke, the reconciler's sync group and startup
refresh; the lock is acquired before the pending/live status check, so a concurrent second grant
sees the committed state (one 200, one 409), a stale DB snapshot cannot re-materialize a revoked
tool or mark newer rows done, and a failed DB activation rolls back through a **DB-derived**
active-dir refresh (other active tools preserved, pending orphan removed; no blind
`remove_active_tool`). It is process-local only (one console process per home; no cross-process
lock). Revoke is **DB-first** (`repo.revoke_tool` before active-dir work; a DB failure
leaves the dir untouched and returns 500; a committed revoke whose sync fails warns, keeps the DB
fact revoked, removes the tool from the catalog when its refresh succeeds, leaves a failed `sync_tool_active` row retried at
startup/reconcile, and returns 200; the old pre-DB `remove_active_tool` is gone). Startup runs
`refresh_tool_active_dirs` (self-locking) before the existing lazy toolhost start/refresh check (so DB-active dirs
are repaired and orphans removed before the "nonempty" check; the existing lazy rule may then start
the managed toolhost; sync itself never starts/stops; a failed startup sync does not block the lazy
rule), then provider reload, catalog refresh and the
startup report; the reconciler handles both actions (load/sync failures are 200 failed facts; only
outbox-table errors 500; both actions at most once per batch; the sync group's load+sync+mark runs
under `tool_active_lock`); warning text ends `retries host-owned
projection writes (MCP catalogs, tool active dirs)`. Freehand: DB active rows decide the desired set;
candidates are authority; active dirs are derived/non-authoritative; last-good preserved; a missing
candidate is a failed fact; no secret/argv; the model cannot write the store; person-triggered only;
no background loop. Tests: **849** MoonBit (console **560** = src 98, server **104**, core 66,
launcher **148**, session 41, db **58**, repo **3**, durable **42**; native **622**; wave 6 adds 16
tests: db +1, repo +1, durable +5, server +9); shell **1931**,
Node **151**, production files **94**, layer gate 7 `ok`/94/8, security gate 6 ok/94 unchanged
(wave-6 figures; the agent bash basics closure and its P0/P1 containment, residual-closure,
nested-bwrap, Freehand-alignment, timeout-fact, home==workdir private-state-hiding and
agent-kernel edge follow-ups below add 1 kernel prompt test,
1 Rust host unit test, 31 `tests/host_tests.sh` assertions, 15
`tests/local_sandbox_tests.sh` bwrap
assertions and 2 `tests/llm_tests.sh` checks — current totals **850** MoonBit / **266** Rust / **1979** shell).
Compatibility: an older wave-5 v7 console treats `sync_tool_active` as an unknown action failed fact
and does not maintain active dirs (no data loss; keep the pre-upgrade backup). Remaining: the
**remaining** main file store (`files.mbt`,
`human_files.mbt`, `artifact_manifest.mbt`, `git.mbt`, `skills.mbt`) and toolhost lifecycle still
in `console/launcher` (Phase 2 not complete; manifest validation placement debt); other cross-store
projections still have no outbox row (uploads/sources/workspaces/snapshot blobs, human files, Git
seeds, skills bytes/enable state); the pre-existing toolhost start/stop-before-row gap remains;
a persistently failing revoke active-dir removal is a stale-dir residual risk (a hot-reloading
toolhost may still serve it until a boundary/reconcile succeeds); last-good active bytes can still be
served while a candidate read fails; `lstat` non-not-found errors are treated as `Unknown`/absent
(host-FS EACCES/EIO edge); a failed startup sync does not block the lazy rule; candidate read is
lstat-then-read (TOCTOU); the toolhost scans hidden/symlinked entries (pre-existing); no
cross-process lock; a journal UI; the target
repository/runtime/durable ports and the Postgres seam (Phase 3); and the rest of Phase 4 — outbox
rows for other cross-store projections, outbox pruning/retention, a person UI and a
background/automatic reconciler. **K8s toolhost
lifecycle and skill delivery remain the platform follow-up**; a browser Audit view and narrow
concurrency/real-runtime coverage are still open.

- **Agent bash basics (closed 2026-12-28; P0/P1 containment + residual-closure + nested-bwrap + Freehand-alignment + timeout-fact follow-ups).**
  The prompt states the command contract factually — capabilities, defaults, bounds, paths and
  wire shapes, not workflow advice (Freehand check:
  [architecture — Agent shell contract](architecture.md#agent-shell-contract)) — and the host
  enforces it: each `exec` is a fresh `bash -lc` in the task workdir (`$PWD`, and
  `$LIMES_WORKDIR` on the local runtime; `cd`/exports do not persist), stdin is `/dev/null`
  (plain and batch), `timeout_s` defaults to 120 when unset (clamped to 1–86400; a default, not
  a fixed policy), combined output is capped at 1 MiB with
  `[output truncated at N bytes]` then `[exit N]`, and a plain or batch timeout keeps the output
  printed before the deadline plus `[killed after Ns timeout]` and exit 124 (matching
  `execute-until`/OpenSandbox). A local shell or agent task's `workdir` must stay inside the
  task workdir (relative, or absolute within it; created if missing; `..`, root/prefix and
  symlinks refused; agent tasks resolve it before recording, so a rejected task leaves no
  meta/ledger row or task directory/log), and a shell task's log path is displayed as
  `$LIMES_SESSION_DIR/log/tasks/<id>.out` (the prompt says a local log is readable with a normal
  command; a remote provider's path may be a URL); `task all` prints a finished shell task's
  line once, a finished agent task with `$LIMES_SESSION_DIR/agents/agent-1`, and running or
  cancelled tasks with `$LIMES_SESSION_DIR/log/tasks/1.out`; an all-background batch lists both
  tasks with their log paths. `BwrapPlan::build` also refuses a workdir equal to/inside the session or a
  symlinked workdir/session directory; the "session root unmounted" guarantee assumes the
  session is outside the bound workdir (deployment `/state` vs `/work`). The CLI's nested
  `LIMES_HOME=$work/.limes` layout is hidden with a fresh tmpfs instead of exposed: when the
  home is strictly inside the workdir the whole home is hidden (`--tmpfs <home>` after the
  workdir bind) and only `memory/`, `log/tasks/`, `skills/` and read-only catalogs are bound
  back inside. When `LIMES_HOME` is the workdir itself (the workdir cannot be hidden), every
  existing private host home tree — `sessions/`, `human/`, `audit/`, `files/`, `uploads/`,
  `workspaces/`, `ephemeral/`, `mcp/`, `tools/` — is hidden with a fresh tmpfs and existing
  host home files `console.db`, `console.db-wal`, `console.db-shm` and `host-bridge.json` are
  replaced with a read-only `/dev/null` bind (`--ro-bind /dev/null <path>`), while the model's
  own files in the workdir (e.g. `keep.txt`) stay visible and writable; the session's
  `memory/`, `log/tasks/` and `skills/` are bound back inside the hidden `sessions/` tmpfs, and
  MCP catalog/skills read-only binds under hidden trees still rebind. A home outside the
  workdir or a workdir inside the home needs no hiding. Residuals: hidden dirs appear as empty
  mountpoints, root files outside the known private list remain workdir content, and a model
  entry named like one of those private trees/files is treated as host state and hidden too —
  keep `LIMES_WORKDIR` separate from `LIMES_HOME` for a clean model tree (Freehand: the model's
  own workdir files remain and host state is hidden regardless). `command_env` sets
  `$LIMES_WORKDIR` to the command's actual absolute workdir on the local runtime. A remote shell
  task's `workdir` is POSIX: trimmed, blank means absent, and anything not starting with `/` — a
  relative path or Windows-style `C:\work` — is refused (`a remote shell task's workdir must be
  an absolute path in the sandbox`), then passed as provider `cwd` (OpenSandbox) with no local
  containment/creation. Unsupported fields are rejected with typed reasons instead of dropped:
  exec/batch `workdir`/`env` (`bad-workdir`/`bad-env`), batch/task stop fields
  (`bad-batch-watch`/`bad-task-watch`), top-level batch `background` (`bad-batch-background: a
  batch has no top-level background: background belongs on each command`; per-command
  `background` is accepted), mixed background/foreground batches
  (`bad-batch-mix: a batch is either all background or all foreground; mixed batches are
  rejected`; homogeneous all-background/all-foreground batches are accepted), a non-spawn task
  `workdir` (`bad-workdir: workdir belongs on a task spawn, not on op <op>`), `done` extras
  (`bad-workdir`/`bad-env`/`bad-background`/`bad-watch`: `done has no workdir field`, `done has
  no env field`, `done has no background field`, `done has no output watcher;
  stop_on, hang_s and stream belong on an exec`), task `background` (`bad-background`), task
  `env` (`bad-env`), non-boolean `background`, non-string task `workdir`; watch fields on
  batch/task/background/done are refused by presence (including `null`/`false`/empty) while
  `background:null`/`workdir:null` count as absent and a single exec's null stop fields keep
  their typed rejections; a single exec with `"background":true` plus stop fields is rejected
  `bad-background: background work is a plain shell task: stop_on, hang_s and stream apply only
  to a single foreground exec`; a rejected command does not run. Markers are appended without
  doubling a trailing newline or adding a leading newline on empty output (`before` →
  `before\n[marker]`, `before\n` → `before\n[marker]`, empty → `[marker]`) for plain/batch/watch,
  human and pattern stops and task logs, so a timed-out task log is `before-task-timeout` then
  `[killed after 1s timeout]` on the next line with no blank line (`wc -l` = 1; the Rust timeout
  test asserts the exact output). A **local** background shell task
  that hits its own `timeout_s` still ends `Cancelled` on the WIT wire (WIT has no timeout
  state), but the timeout is a durable host fact in three layers: (1) its log ends with
  `[killed after Ns timeout]`; (2) the **task ledger** `log/tasks/index.jsonl` end event gets
  `"timed_out": true` when its own deadline fired (absent for an explicit cancel/person stop;
  replayed from the ledger on resume); (3) the **session journal** `task.finished` gets
  `"timed_out": true` when the terminal is observed (poll/wait/cancel/all), with `status` remaining
  `cancelled` and detail empty (absent otherwise); `Tasks::timed_out(id)` feeds it. `task all`
  records terminal `task.finished` facts for every terminal local or remote task it observes,
  through the same `journaled_tasks` seen set as poll/wait/cancel (whichever call observes a
  terminal first writes it, so a listing-only model still leaves the outcome in the journal; a
  remote task observed through `task all` records status but never `timed_out`). An explicit
  cancel leaves no marker and no `timed_out`; a remote provider's timeout state/log is
  provider-side (OpenSandbox maps exit 124 to `Done`, no host marker or `timed_out`). The model
  still sees only its log marker and `Cancelled` state; the ledger/journal `timed_out` facts are
  host/person facts — the model acts on the marker/state, the host records the fact and makes no
  auto-retry, auto-cancel or stop decision (Freehand:
  [architecture — Agent shell contract](architecture.md#agent-shell-contract)). Journal
  `task.requested` carries the requested
  `workdir` (null or string; the resolved actual directory is in a local shell task's `exec_log`
  and in an agent task's child command facts only when the child runs commands; `task.started`
  has no `workdir`, and a remote provider's `cwd` is not recorded); the prompt states the
  all-or-nothing batch background rule and the other wire rules factually — no workflow advice
  (the prompt test asserts no "send two replies", "combine them in one line" or "set timeout_s
  to the time it deserves") — and qualifies the process-namespace claim with "When the host
  allows it". **Residuals:** exec/batch still take no per-command `workdir`/`env` (sending either
  is rejected) and batch/task stop fields are unsupported (rejected); remote shell `workdir` is
  provider-defined, POSIX absolute-only, with no local containment/creation; remote
  `$LIMES_WORKDIR`/`$LIMES_SESSION_DIR` may differ (only `$LIMES_TRANSCRIPT` is injected); a
  nested `LIMES_HOME` is hidden with a fresh tmpfs (whole home when strictly inside the workdir;
  when `LIMES_HOME == workdir`, existing private home trees get tmpfs and existing
  `console.db`/`console.db-wal`/`console.db-shm`/`host-bridge.json` get a read-only `/dev/null`
  bind, while the model's own workdir files stay visible; hidden dirs appear as empty
  mountpoints, root files outside the known private list remain workdir content, and a model
  entry named like one of those private trees/files is treated as host state and hidden too —
  keep `LIMES_WORKDIR` separate from `LIMES_HOME` for a clean model tree; the model's own
  workdir files remain and host state is hidden regardless); a local
  background task's wire state stays `Cancelled` on timeout while its log marker, task-ledger
  end event and journal `task.finished` carry the timeout fact (a remote timeout is provider-side,
  with no host marker or `timed_out`); a remote `Task.at` is the
  provider URL; plain/batch truncation keeps head and tail while streaming keeps tail only; no
  PTY/interactive stdin; `&` backgrounding is still not a lifecycle. Tests: **+1** kernel prompt
  test (`prompt: bash basics are stated honestly`; wasm only; assertions extended with the factual
  wording/no-workflow-advice checks; protocol test replaced, count unchanged), **+1** Rust unit
  test (`plain_exec_deadline_timeout_keeps_partial_output`, now asserting the exact
  `before\n[killed after 1s timeout]` output), **+31** assertions in
  `tests/host_tests.sh` (234 `ok` lines: stdin EOF on plain and batch, timeout partial output +
  marker on plain and batch, shell-task workdir + `$LIMES_WORKDIR` parity, escaping
  shell/agent workdirs rejected, a rejected workdir starting no task and creating no agent
  session, unsupported fields including mixed batch and non-spawn
  `workdir` rejected with no command run, timed-out task log partial output + marker with no
  blank line, explicit cancel log no marker, a timed-out task recording `timed_out: true` in
  journal and task ledger (`true|true`), an explicit cancel recording no `timed_out` in either
  (`absent|absent`), journal requested `workdir`, readable log path,
  `task all` log once plus finished agent, running and cancelled task paths, an all-background
  batch's two `[task N]` handles/logs and `task all` entries, background+stop rejection) and
  **+15** bwrap assertions in `tests/local_sandbox_tests.sh` (63
  `ok` lines with bwrap: task workdir subdirectory, session root hidden, escape rejected, six
  nested-`LIMES_HOME` assertions: nested run/summary, workdir cwd, hidden session records
  and home state, readable `$LIMES_TRANSCRIPT`, writable workdir; and six same-home assertions
  for `LIMES_HOME == workdir`: run/summary/cwd, session records + private home trees +
  `console.db` hidden, `$LIMES_TRANSCRIPT` readable, and the model's own `keep.txt` writable;
  the extended bwrap unit test — home==workdir cases, `--ro-bind /dev/null` file bind,
  `keep.txt` not hidden — and the timeout-fact assertions in the existing host tests add no
  Rust test function, so Rust stays 266); `tests/llm_tests.sh` adds **2** test cases (21→23: the
  second-overflow typed error and memory-kept/no-third-request checks; the protocol
  unknown-action test expects `exec, task or done` with `job`/`subagent` legacy aliases).
  Current totals: **850** MoonBit (wasm 117 / js 111 / native 622; console 560 unchanged), **266**
  Rust, **1979** shell checks; Node 151, production 94, layer 7 `ok`/94/8 and security 6 ok/94
  unchanged.

- **Next main track — security and evidence.** With the local file story complete through P2
  and the console registries person-managed in v0.21.0 and the local-first entry closed for
Linux, Windows/Kiri and macOS, the next main track is the
  security/evidence stack: egress control (item 6), tamper-evident evidence (item 5), a
  gateway spend ceiling (item 3) and short-lived credentials (item 4) — the precondition for
  letting capabilities, including proposed tools, grow. Playwright (item 8), a first-party DB
  inspect/backup/prune CLI and the remaining live Windows/Kiri/macOS runtime evidence are
  smaller items tracked beside them.
- **K8s follow-up from v0.21.0 — a later ADR, not part of the security track.** Move the
  console-managed `limes-toolhost` lifecycle and skill delivery onto Kubernetes. The
  secret-store wiring landed post-v0.21.2 (`limes-console-secrets` PVC at `/config/secrets`,
  init container for uid 1000) and console provider leasing works without a key Secret; the
  pre-v0.21 provider-key Secret form still works (ignored with a warning under lease), and
  the toolhost example/skills ConfigMap shape is unchanged until toolhost/skills move to K8s.
- **Then — P3 connectors and object storage**; the workspace-files/executor contract comes
  later still.
- **Frontend follow-ups — future, non-blocking.** All views — including the v0.21.0
  **Providers / MCP / Skills / Toolhost / Secrets / Retention** views and the session provider
  control — are on the Luna CSS Style API, mounted once and updated fine-grained through
  `ui/src/components.mbt`; optional:
  static compile/precompile (Node 24), JS minification/code-splitting, Playwright (item 8)
  and further style-runtime trimming.
- **CI/release follow-ups — future, non-blocking.** Update branch/tag protection or ruleset
  required checks for the current job names (`ci` no longer runs on tags); cache/wall-time
  tuning is optional. The toolhost image now publishes with the runtime/console images; the
  `limes:code-moonbit` builder, the slim local console variant and `just bindings` remain main/PR CI checks, so a
  tag relies on main CI at the same commit.
- **Tool plane Phase 2 — future, not the next track.** The approval UI shipped in v0.19.1 and
  the person MCP registry in v0.21.0; follow-ons after Phase 1: capability grammar v2 with
  partial grants/effective manifests, workspace tools or a session executor, `value_ref`/
  secret broker, version upgrade/rollback beyond one row per `(name, version)` and one live
  name, bulk approval, automatic/background MCP discovery, OAuth refresh and
  multi-node/HA. Phase 1 deliberately excludes these (see the
  [v0.19.1 release notes](releases/v0.19.1.md#not-in-this-release)); person-configured MCP
  servers cover external/manual artifacts.
- **SQLite Phase 2/3 are trigger-based, not scheduled** — only for a cross-session
  evidence/audit query single-writer `console.db` should not carry, a multi-writer/
  multi-replica need, a tamper-evidence requirement files cannot meet, or an HA requirement.
  Until then `console.db` stays the single-node local WAL store (now schema v7); there is no
  DB service in the local-first path.
- **Deferred, not in the next track:** PR creation/`gh`, SSH remotes, force push, a zip bundle,
  live project checkouts, multi-repository sessions, P3 connectors/object storage, automatic
  tool deactivation, tools baked into the image, OCI signing/marketplace, per-session
  toolhost sidecars and per-user RBAC.

**P2 is no longer pending.** The host bridge, local folder snapshot/save flows and lifecycle
shipped in v0.20.0; the remaining non-goals (no live sync/mounts, no arbitrary path, no
bridge in K8s/remote, no Git via bridge, no secret include override, no zip, no model folder
access, no Windows CI picker test, no folder-path persistence) are deliberate limits, not
deferred work. Session file I/O is complete through P2; P3 connectors/object storage are the
next file-related work after security/evidence.

**v0.21.0 is no longer pending.** Person-managed providers/MCP/skills/secrets and the
console-managed local toolhost shipped; the remaining gaps are explicit rather than deferred
silently: K8s toolhost lifecycle/skill delivery (above; the K8s secret store/lease wiring landed
post-v0.21.2), automatic MCP discovery and OAuth refresh-token custody; Windows/Kiri env
forwarding and the macOS entry landed in the local-first closure pass
([limitations](limitations.md)).

The **local sandbox** (item 2) remains the active runtime track, the security stack of
[ADR 0005](adr/0005-security-posture.md) (items 3–6) is the next main track, and in-house Wasm
workloads ([ADR 0028](adr/0028-wasm-workloads-deferred-adopt-oss.md)) and real OpenSandbox
integration ([ADR 0009](adr/0009-execution-sandbox-split.md) update) are deferred under
[Deferred, adopt later](#deferred-adopt-later). A typed `tools` sixth import is **not**
deferred — rejected
([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)) — and is under
[Deliberately not built](#deliberately-not-built).

1. **The Wasm tools closed loop — build, serve, call, and person-managed MCP (M1 2026-12-20; model-proposed Phase 1 v0.19.0; person registries and managed toolhost v0.21.0).**
   M1 shipped the loop `limes-forge` → `limes-toolhost` → gateway → console registry →
   `limes-mcp` ([ADR 0017](adr/0017-tool-artifacts-and-toolhost.md),
   [ADR 0018](adr/0018-toolhost-lifecycle.md),
   [ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md),
   [mcp.md](mcp.md#the-tool-loop-closed)): the `limes:code-moonbit` builder
   (`LIMES_ALLOW_FORGE`/`allow_forge` best-effort, image the real gate), `limes-toolhost`
   (no compiler or key) and `tests/tool_loop_tests.sh` in `just check`. Phase 1 (ADR 0033,
   v0.19.0) added **proposal → validation → capability grant**: `tool.propose` on
   `limes_control`, not a sixth import; pure-compute tools auto-activate (`session` default,
   `LIMES_TOOL_AUTO_GLOBAL=1` allows `shared`); capabilities are person-approved via
   **Proposals** or `/api/tool-proposals`; the console is the single writer of `console.db`.
   **v0.21.0 (ADR 0035)** moved the MCP server registry and credentials into `console.db` +
   the console secret store, added the **MCP / Skills / Toolhost** views (write-only secrets,
   optional MCP tool lists, Git skill import) and made the local toolhost a console-managed
   container from the dedicated `ghcr.io/xudaotutou/limes-toolhost` image (`LIMES_TOOLHOST_URL`
   is an external override only); the old file registry and `register`-as-console-input path
   are gone. Phase 1 still has no auto-capture/counter/implicit `reusable`, no automatic
   deactivation, executor routing, workspace tools or partial capability narrowing. A
   structurally separated sandbox still needs the MCP broker; automatic tool discovery,
   OAuth refresh and a stateful SSE client remain
   [MCP Phase 2](mcp.md#phase-2-what-is-deliberately-missing); K8s toolhost lifecycle is
   out of scope in v0.21.0; no marketplace or OCI signing. **M2 — native calls — is
   withdrawn:** the typed `tools` sixth import was rejected; the five imports stay final and
   `limes-mcp` stays the call path, its one-shell-round-trip and gateway-reachability limits
   accepted ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)).
2. **Local sandbox as the default isolation story.** `LIMES_LOCAL_SANDBOX=auto` picks
   bubblewrap when the host probes it usable and otherwise degrades; commands already run in
   their own user/PID namespace where the host allows, and `tests/local_sandbox_tests.sh`
   covers the mount view, `share`/`isolate` network, deadline kill and `limes stop`. Open:
   (a) decide whether `auto` (rather than today's `none`) becomes the default once proven on
   the target runtimes — Docker/Kiri often deny nested user namespaces and `--unshare-pid`
   proc mounts; (b) prove the bwrap + per-command namespace combination on a real Docker/Kiri
   host, not only this dev container; (c) the limits that stay: no seccomp filter, no cgroup
   CPU/memory/PID limit, `LIMES_LOCAL_SANDBOX_NET=share` keeps the gateway reachable while
   `isolate` cuts egress and the gateway together; (d) keep `limes doctor` reporting what is
   in force. Egress (item 6) and these gaps are the work; the container remains the boundary.
3. **What the gateway may refuse.** MCP routes require the per-session capability token, but
   model routes remain an unauthenticated loopback server in the agent's network namespace, so
   a command can still spend outside the host's tree budget (the ledger records it). An
   authenticated channel is hard when both share a uid; a gateway-side spend ceiling is the
   cheap backstop. Decide before calling the economics done.
4. **Credential issuance, as a platform capability.** Short-lived, per-repository tokens
   (GitHub App installation tokens, OIDC → STS) make "no long-lived key in the workspace" true
   by construction. The runtime should not grow an issuer: it accepts what a platform mints.
   Model-provider keys cannot be ephemeral (ADR 0005), so the gateway/console lease stays the
   answer (console management in ADR 0016).
5. **A record that is evidence, not just a record.** `exec.jsonl` is chained but lives where
   the model can write, so "who can prove what happened" still ends at the gateway.
   Tamper-evident evidence needs a witness outside the sandbox — a signing route, an
   append-only sink, or ADR 0004's second execution boundary.
6. **Command egress control.** The credential is out of the sandbox but the network is not,
   and `unshare -n` is denied inside the container (measured). ADR 0009 kept egress **open by
   default** and moved the question to the provider; with OpenSandbox real integration
   deferred, it belongs to local-sandbox work. On Kubernetes, the session Pod has unrestricted
   egress by default and no NetworkPolicy, so it can reach cluster services and cloud node
   metadata; `deploy/networkpolicy.yaml` is the opt-in first step — a Pod-level step a person
   applies — but enforcement is the CNI's (`kind` does not enforce one) and untested on a
   cluster that enforces one.
7. **Streaming, richer stops and a live tail — implemented (WIT 0.3.0).**
   Stage C shipped 2026-12-20: `limes:agent@0.3.0` adds `execute-stream` over an `exec-event`
   stream (`chunk`/`finished`/`failed`), an `execute-until` pattern list and a `hang_s`
   silent-command window; the guest loop reads chunks and can drop the stream to stop the
   command. Host streaming covers local, mock and OpenSandbox (mock-tested while real
   integration is deferred); streaming `exec.jsonl`/journal rows and `last-command.txt` are
   unchanged ([ADR 0027](adr/0027-streaming-observations-implemented.md)). Multiple patterns
   plus hang detection landed with it, and `limes watch` tails a live
   `<session>/log/live-command.txt` (the final timeline row still repeats the output). It
   changes *who decides* mid-command (guest/harness stateful policy vs one host substring);
   the model still runs at turn boundaries and receives output at turn end. Still open: a
   console live view and `error-context`, which the MoonBit generator cannot handle.
8. **A real browser in CI.** The wire test proves the DOM and requests against jsdom, not
   rendering, layout or focus. A Playwright job is the missing half, and belongs in CI because
   the development container has no `libglib`/`nss`.
9. **Keep the release workflow honest.** Since v0.19.3 a tag runs only `release.yml` (also on
   `main` pushes for `edge` and manual dispatch, optionally without publishing), and the final
   main/tag run gates each release — green on `v0.15.0` (musl build, `version`, `doctor`, an
   offline session, and the gateway refusing to start without a credential). Next tags should
   keep paying that cost so the path cannot rot.
10. **Session file I/O — P0/P0.1/P1a/P1b/P2 shipped; P3 connectors next.** P0/P0.1, P1a and
    P1b shipped 2026-12-21 — uploads or one Git repo/Project source, workspace/diff,
    artifacts, human files on `/human/files`, declared `outputs/artifacts.json` (the
    `record_artifact` path as a model-written manifest, since the toolhost has no workspace
    mount), patch export and person-initiated push; schema v2/v3, eleven audit actions
    ([history](#session-file-io-sources-workspace-artifacts-2026-12-21),
    [P1a](#human-files-declared-artifacts-and-schema-v2-p1a-2026-12-21),
    [P1b](#git-sources-projects-patch-export-and-push-p1b-2026-12-21)). PR creation, SSH
    remotes, force push, a zip bundle, live project checkout, multi-repository sessions and an
    MCP `record_artifact` call form remain future. **P2** shipped 2026-12-22 in **v0.20.0**:
    local-only loopback host bridge in Linux `limes-console` and Windows
    `tools/limes-launcher` for native folder pick/snapshot ("Open a folder…") and "Save to
    folder…" ([ADR 0034](adr/0034-local-host-bridge.md),
    [P2 section](#v0200--local-host-bridge-p2),
    [release notes](releases/v0.20.0.md)). **P3:** connectors and object storage are next
    after security/evidence; the workspace-files/executor contract (a later,
    person-configured capability with enforced `fsRead`/`fsWrite`) comes later still.
    Deliberately not in those phases: host mounts as the primary UX, live bidirectional sync,
    a sixth guest import — file sessions stay shell sessions until that capability lands
    ([ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md),
    [limitations](limitations.md)). File I/O added no package; SQLite later added `console/db`
    as the sixth console package (ADR 0032).
11. **Control-plane store — Phase 2 and 3 (SQLite per domain, then Postgres), trigger-based.**
    Phase 1 shipped 2026-12-21 ([ADR 0032](adr/0032-sqlite-wal-control-plane-store.md)):
    `console.db` holds launches, `request_id` idempotency, quota/retention inputs, audit,
    file facts, tool tables and — since **v0.21.0** (schema **v5**, ADR 0035) — the person
    registries `providers`/`provider_sessions`, `mcp_servers`/`mcp_server_sessions`, `skills`,
    `secrets` (metadata + fingerprint only) and `toolhost` (v2/v3 added
    `human_files`/declared artifacts, Git rows/`projects`; v4 the tool tables). **Phase 2:** per-session `session.db` and gateway `usage.db`, migrating
    the session record and hash-chained usage ledger into their own trust-domain databases
    with import/migration and the same WAL/local-FS constraints. **Phase 3:** Postgres (or
    another server DB) for multi-node/HA Kubernetes, shared-store backups and failover; K8s
    stays local-first and single-node until then. **Both are trigger-based, not scheduled:**
    Phase 2 starts only for a cross-session evidence/audit query single-writer `console.db`
    should not carry, a multi-writer/multi-replica need, or a tamper-evidence requirement files
    cannot meet; Phase 3 only when multi-node/HA is required. Until then Phase 1's
    single-writer `console.db` stays and there is no DB service in the local-first path. Also
    open: Windows/Kiri WAL beyond WSL ext4 and a first-party DB inspect/backup/prune command.
    Deliberately not in any phase: one physical database for all trust domains, a WAL DB on
    NFS/RWX, or a DB service in the local-first path.
### Deferred, adopt later
- **Wasm workloads.** No in-house runtime ([ADR 0028](adr/0028-wasm-workloads-deferred-adopt-oss.md)):
  no `WorkloadArtifact`, `WasmSandbox`, `run_module`, module cache or `workload` variant; the
  P0–P4 design in [Wasm workloads](wasm-provider.md) is the adoption checklist. When a need
  appears, integrate a mature OSS runtime (wasmtime CLI/library in its own container, WasmEdge,
  WAMR, SpinKube/containerd-wasm-shims, a K8s RuntimeClass) behind
  `work`/`SandboxProvider` or as the toolhost's execution backend, keeping: a separate
  WASI-only engine/linker (never the agent's five-import linker), a separate process/container
  for untrusted modules, digest + preopen allowlist, fuel/epoch or an equivalent bound, and no
  sixth import unless a `workload` variant on `work` is needed.
- **Real OpenSandbox integration.** The provider SPI, client, mock conformance tests and
  `deploy/opensandbox/` stay; real deployment and gates G1–G3 are deferred (ADR 0009 update).
## v0.6.0 — one runtime, and async imports
The POSIX shell driver was removed: `limes` is the only runtime, one session per process, and
`sessions`/`show`/`ship`/`adopt`/`kernel`/`doctor` moved in, including moving a session
between nodes with per-file hashes. WIT imports became `async func` over one tokio runtime
(two 1 s commands: 2.02 s → 1.01 s — [async WIT](async-architecture.md)), `execute-many`
batches commands in one reply, and a deadline kills the whole **process group** (SIGTERM,
250 ms grace, SIGKILL) so a timed-out `make -j` cannot keep writing.
## v0.7.0 — the person can talk back
`control` added the human channel, the transcript learned `[human] ...`, and a session reads
its inbox at a turn boundary; the `meter` gave the model its cost number, and a cleared
transcript is honoured instead of echoing stale context. Sub-agents arrived opt-in with a
workdir each and one registry per session — on by a flag, because an inherited variable must
not start a second model loop. **Process ownership**: the host became a child subreaper and
sweeps anything reporting it as parent but belonging to no command, killing and reaping a
`setsid` escapee.
## v0.8.0 — the key leaves the sandbox
The model could read `ORBIT_API_KEY` from its own `env` and, after the variable was dropped,
from `/proc`. The key moved to a gateway sidecar sharing only the network namespace
([ADR 0003](adr/0003-isolation-gateway.md)). **One task lifecycle** — spawn, poll, wait,
cancel — now serves background commands and sub-agents, created on first use, and a stale
signal no longer outlives its process. The four-harness benchmark named the polling tax
([benchmarks](benchmarks.md)).
## v0.9.0 — the gateway in MoonBit, and an image you can pull
The credential gateway was rewritten in MoonBit (the language boundary is a trust boundary).
The first tag published an image to ghcr.io with provenance; Compose and a Kubernetes Pod
became the two deployment files; the security posture became a written stack
([ADR 0005](adr/0005-security-posture.md)). Task outcomes append to `log/tasks/index.jsonl`
and replay on resume, so a restart turns "unknown task" into "exited 0 at log/tasks/3.out".
## v0.9.1 — MIT, with the Apache copy the vendored runtime needs
The project was MIT; the vendored MoonBit async runtime is Apache-2.0, so its licence and
per-file headers ship beside it rather than being absorbed.
## v0.10.0 — one reader, and the forgery hole closed
`limes-session` became the one crate that reads a session layout. A model could speak in a
person's voice (`echo '{"pwned":1}' >> "$ORBIT_INBOX"`), so inbox variables were stripped from
the command environment, the human directory became a read-only mount with one owner, and
session state moved off the workspace volume. The skills catalog, gateway ledger and a luna
spike (a browser UI rendering and reacting in a real DOM) started here.
## v0.11.0 — the control plane ships
The console: a JSON API that lists, reads, messages and stops sessions with a `Launcher` for
`local` (podman/docker), `k8s` and `none`
([ADR 0006](adr/0006-console-control-plane.md)). A multi-user identity layer shipped here and
was removed on 2026-12-16: the console is single-operator now — one shared bearer token,
operator label, owner attribution, quotas ([ADR 0011](adr/0011-single-operator-console.md)).
MCP tools go through the gateway, so the client holds no credential. The hash-chained ledger
got an independent verifier (`verify`/`summary`/`spend`/`export`/`seal`), and the disposable
workspace: `--ephemeral` returns `workspace.diff`, `--apply` carries edits back, person-only.
## v0.11.1 — a launched session keeps the manifest's properties
The launcher now builds the same mounts and environment the manifests do.
## v0.11.2 — the numbers are gated on the chain
`summary`/`spend`/`export` used to report numbers from a tampered ledger with exit 0. They
refuse to (`--allow-broken` looks anyway), and a gateway call whose line cannot be written is
a 500 naming the setting, not a silent 200.
## v0.12.0 — what actually ran
The host now appends one hash-chained line per command to `<session>/exec.jsonl`, checked by
the same verifier, so an edit breaks at the line it happened. It is the host's word, not a
proof against the model — the file is in a directory the model can write; the limitation is
written down ([audit](audit.md), [limitations](limitations.md)).
## v0.13.0 — the terminal door
`limes watch` / `say` / `stop`: what the TUI did without a full-screen application, so a
machine with no service still has a way in and the actions compose in a pipeline. One function
now decides where a person's message goes — the console and terminal used to write different
files, so a message to a console-launched session landed where the host never reads.
## v0.14.0 — the browser can start sessions, and the TUI is gone
`POST /api/sessions` and `DELETE /api/sessions/{id}` became reachable: a New-session form, a
two-click Delete, and the API's refusals verbatim (a read-only deployment answers 501 and the
page says so). The TUI was deleted in the same release. The wire test (98 assertions in jsdom)
runs in CI.
## v0.15.0 — the command gets its own namespace, and a toolbox
Each command runs in its own user+PID namespace (`busybox unshare`, +1.38 ms measured), so a
broad `pkill -f` cannot signal `limes` and `ps` shows only that command; a host forbidding
nested namespaces degrades to the shared namespace, and `limes doctor` reports the mode
([ADR 0004](adr/0004-execution-boundary.md), revision). A toolbox image — runtime plus jj
0.48.0, deliberately without git or a remote
([ADR 0007](adr/0007-tools-and-verification.md)) — gives local history without adding tools to
the shipped image. The licence moved to Apache-2.0 with a `NOTICE`.
## v0.16.0 — the harness is a choice, and the budget is the tree's
The loop became a library and a harness a policy component over it (`kernel/loop/`, with
`minimal` and `plan` shipping); the operator loads `LIMES_HARNESSES` and the **model** picks
one when delegating: `work.spawn(kind=agent)` must name a harness, an unknown or missing name
is a refused turn, and a shell task may not name one. Every harness uses the same linker and
typed imports ([ADR 0008](adr/0008-harness-selection.md)); the session record carries
`harness` plus the component digest, the task ledger names each delegated task's harness,
`limes doctor` lists the set, and the console shows the loop on the session and each subtask.

The ceiling moved from the process to the tree: every agent under a session charges one
counter (`crates/host/src/budget.rs`), so a sub-agent cannot spend a parent's budget, and
`state.usage().cost-micros` reports tree spend; a resumed session keeps earlier spend.
Provider credentials were removed from command environments. The experiment ships as
`bench/harness-arms.sh` (minimal, plan, model-chosen), unmeasured until it runs against a
frontier model. Also new: `AGENTS.md` and `scripts/check-docs.sh` in `just check`.
## The contract regrouped: five imports (WIT 0.2.0)
Seven imports became five: `work` (`executor` + `tasks`), `control`, `memory`, `llm` and
`state` (`config` + `meter`). `limes:agent@0.2.0` requires rebuilding a `0.1.0` harness;
Freehand invariants are unchanged (2026-12-14 update of
[ADR 0002](adr/0002-rust-host.md)). The current `0.3.0` keeps the five imports and adds
streaming and stop/hang shapes (item 7,
[ADR 0027](adr/0027-streaming-observations-implemented.md)).
## Reopened: the command runs in the agent's container, until a deployment opts in
ADR 0004 left commands in the agent's container and recorded four triggers for reopening it,
with a second sandbox measured at +96 ms through `podman exec` and +1–3 ms for a socket
design. Two triggers fired — real egress control and a microVM-class platform — and
[ADR 0009](adr/0009-execution-sandbox-split.md) made the executor its own boundary, described
by the Tier the deployment reaches, with production K3s + a gVisor/Kata RuntimeClass.

The in-repo `crates/sandboxd` / `LIMES_SANDBOX=uds` / Compose profile was **removed on
2026-12-13** for OpenSandbox behind a `SandboxProvider`/`SandboxSession` SPI, because remote
isolation, lifecycle and supervision are a product's job. `LIMES_SANDBOX` is
`local|auto|opensandbox`; the local lightweight form is bubblewrap
(`LIMES_LOCAL_SANDBOX=none|auto|bwrap`); default `local`/`none`; the provider path is
mock-tested only (gates G1–G3 open). **On 2026-12-20 two lines were deferred**: real
OpenSandbox integration (SPI, client and mock tests stay) and in-house Wasm workloads
([ADR 0028](adr/0028-wasm-workloads-deferred-adopt-oss.md): adopt a mature OSS runtime when a
concrete need appears). Active execution-sandbox work is the local sandbox; active Wasm work
is the tool-plane closed loop (item 1). The **consumer path** (2026-12-19) keeps the container
pair on Kiri/Docker/Podman without K3s and narrows the shell with `bwrap` inside the agent
container; a separate Wasm runtime container is part of the deferred route
([Wasm workloads](wasm-provider.md)).
## Unified deployment: a containerized console and the socket launcher (2026-12-20)
The console stopped having a host-native path. [ADR 0030](adr/0030-containerized-console-and-socket-launcher.md)
makes the console server run in a container in every shape: Linux `limes-console
setup`/`start`/`down` and Windows `tools/limes-launcher up`/`down`/`status` start the
`limes-console:dev` container on `limes-console-net`; single-host sessions are created only
through the generalized **socket launcher** (`LIMES_LAUNCHER=socket`, profiles
`kiri|docker|podman`) over the Engine API; Kubernetes runs the same image as a Deployment
(`LIMES_LAUNCHER=k8s`). **Soft stop returns on the socket path** via `kill?signal=SIGUSR1` to
the agent container (`limes` is PID 1); K8s stays 501; the legacy host-CLI launcher is
compatibility only. The toolhost's local recipe is a container on `limes-console-net` at
`http://limes-toolhost:19876/mcp`; the registry file mounts read-only into the console. Evidence
is the recorded Windows/Kiri E2E, unit tests with a fake Engine exchange and the CI-only
`tests/console_container_tests.sh`; a Docker-host soft-stop run, Podman `keep-id` and the
root/non-root Linux bootstrap still need a target-machine record
([limitations](limitations.md)). **What remains:** K8s soft stop (an exec/signal helper or an
in-Pod agent), a toolhost sidecar if the operator step is ever automated
([ADR 0018](adr/0018-toolhost-lifecycle.md)), consolidating the two host entries, and live
Docker/Podman verification of the Linux bootstrap.
## Session file I/O: sources, workspace, artifacts (2026-12-21)
**P0 shipped 2026-12-21** ([ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md)):
two-step streaming uploads (`POST /api/uploads` → `PUT /api/uploads/{id}/content`) stage under
`<home>/uploads/` and materialize into the read-only seed `workspaces/<session>/sources/`;
consumed staging is cleaned on success, and a failed launch rolls the seed back and keeps
staging. Bounded workspace/diff routes serve safe previews (UTF-8/raster; HTML/SVG as source;
PDFs download-only) and bearer-header blob downloads. `outputs/` is snapshotted lazily into
host-owned `files/<id>/artifacts/` once not running, plus pin/Keep; snapshots outlive the
working copy and `ephemeral/` pruning. File sessions need `allow_shell: true` (UI **Run
commands**; grant `fsRead: true`, `fsWrite = allow_shell`). On K8s,
`LIMES_LAUNCHER_STATE_PVC` makes the Pod's `/work` a read-only PVC from `subPath:
workspaces/<session>` and the console mounts `/state/workspaces` + `/state/ephemeral`; file
facts stay on the console's own `/state` PVC. Without the claim `GET /api/host` reports
`files: false` and uploads/create-with-sources are 400 (`none` launcher keeps 501 for
create). **Evidence:** package tests for store, routes, previews, traversal, limits and K8s
manifests; 43-case golden unchanged; container-smoke files phase in CI
([verification](verification.md)).

**P0.1 (same day):** file facts moved out of the agent-writable
session record into host-owned `<home>/files/<session>/` (local `/state` read-only; K8s own
PVC), and shell consent became explicit (attaching files never ticks **Run commands**; Create
is blocked until the person ticks it; removing the last file resets it). Durable rules: the
**Freehand check** in
[ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md#freehand-check); file-facts
metadata later moved into `console.db`, snapshot bytes stayed files.

**What remained:** P2 (local-only loopback bridge, shipped in v0.20.0 —
[P2 section](#v0200--local-host-bridge-p2); `GET /api/host` carries
`host_bridge: {"url","token"} | null`) and P3 connectors. No host mounts, live sync or
mid-session source changes in P0/P1a/P1b/P2; a tool-first file path needs a workspace-files MCP
capability with enforced `fsRead`/`fsWrite`, not a typed import. **P1a** and **P1b** shipped
the same day, below.
## SQLite WAL control-plane store: Phase 1 `console.db` (2026-12-21)
Structured control-plane facts moved from JSON/JSONL into one SQLite WAL database,
`<home>/console.db` — **Phase 1** of
[ADR 0032](adr/0032-sqlite-wal-control-plane-store.md) (shipped 2026-12-21). The DB (`0600`)
holds `launches` (exact `record_json` + indexed `ts`/`session`/`request_id`; append-only
triggers), `console_audit` (append-only), `file_sessions`/`sources`/`artifacts`, `meta`,
schema `user_version=1` (P1a migrates to v2); WAL verified on open (no fallback),
`synchronous=FULL`, `foreign_keys=ON`, `busy_timeout=5000`, `wal_autocheckpoint=1000`;
`request_id` is not unique (stop copies repeat it; replay uses the newest row). **New sixth
package `console/db`** (eighteen tracked interfaces) owns schema, migrations and the one-time
importer via `moonbit-community/sqlite3@0.2.5` (Apache-2.0; SQLite 3.49.1; native+wasm;
transitive `moonbitlang/async`, declared 0.22.7, resolved 0.22.11), statically linked, with no
C files or hand-written bindings (`ffi.mbt` has only libc `chmod`/`rename` externs).
`console/launcher` and `console/core` call it; `console/server` writes no files
(`/api/projects` rows go through `console/db`); `check-console-security.sh` allow-lists
`console/db` for `.imported` renames. The first build's in-repo SQLite 3.55.0 amalgamation
(`native.c`, `LICENSE.sqlite`) was replaced by this client before release (ADR 0032 update).

**Legacy import:** first open imports `launches.jsonl`, `console-audit.jsonl` and
`files/<session>/{sources,artifacts}.json` in one `BEGIN IMMEDIATE` (torn/malformed entries
skipped), sets `legacy_imported`, and renames consumed files `<name>.imported` best-effort;
new sessions do not write them; no automatic downgrade (rollback is manual). **K8s/WAL:**
`console.db` (+ `-wal`/`-shm`) is on the console's own `limes-console-state` PVC, not the
shared claim; WAL needs a local POSIX FS (no NFS/SMB/RWX), so K8s stays single-node in Phase
1; Windows/Kiri needs a WSL ext4/Kiri volume, not DrvFs; one console replica. **What stays
files:** snapshot blobs, upload staging, seed, ephemeral/diff, `sessions/<id>/`,
`audit/usage.jsonl`, transcripts, human channel, MCP registry/catalog, config/keys and tool
artifacts. **Evidence:** `console/db`, caller/server tests; candidate goldens re-recorded for
the DB store/error text (43); container smoke (0600, WAL, rows, no legacy JSON, snapshot
files); static `just moon-console-musl` link; deploy parity; no live Docker/K8s DB run
recorded.

**v0.21.0 update (schema v5, ADR 0035):** the person-managed registries move into
`console.db` — `providers`, `provider_sessions`, `mcp_servers`, `mcp_server_sessions`,
`skills`, `secrets` (metadata + fingerprint only) and the singleton `toolhost`; secret values
stay in the console secret store (`LIMES_CONSOLE_SECRETS_DIR`, local `/config/secrets`) and
the DB stores only `credential_ref` ids. A v4 DB migrates to v5 with the seven tables created
empty; there is no import from the removed file registries. The old "what stays files" list
is now: secret values, imported skill bytes under `<home>/skills/`, tool artifact bytes, MCP
catalogs, config/keys, snapshots and session records. **What remains:** **Phase 2** —
per-session `session.db` and gateway `usage.db`, with import/migration; **Phase 3** — Postgres (or another server DB) for multi-node/HA,
backups/failover and the shared-store seam. Both are trigger-based, not scheduled
([What is next](#what-is-next)); K8s stays local-first, single-node until then. Also open:
Windows/Kiri WAL beyond WSL ext4, first-party DB inspect/backup/prune tooling; a DB on
NFS/RWX or one physical DB for all trust domains stays rejected.
## Human files, declared artifacts, and schema v2: P1a (2026-12-21)
Shipped 2026-12-21 alongside schema v2 (ADR 0031 P1a update; ADR 0032 schema v2 update),
adding two things and changing no imports, gateway, toolhost or sources rules:

- **Human files on `/human/files`.** In a **running** session, attach from the composer
  (**Attach file**): two-step staging upload, `POST /api/sessions/{id}/human-files`, listed by
  `GET`; bytes on the human channel at `<home>/human/<session>/files/<relpath>` (host-owned;
  read-only `/human/files/<relpath>`; K8s `limes-human-channels`), metadata in `console.db`
  (`human_files`). They are **not sources**: no seed copy, `sources` row, restart, workspace
  change or **auto message** — the UI shows the agent path and the person tells the model.
  Shared source limits (`LIMES_MAX_UPLOAD_BYTES`, `LIMES_MAX_SOURCES`,
  `LIMES_MAX_SESSION_SOURCE_BYTES`, no new env var); same name → 409, no overwrite, no delete
  in P1a; persist across `down`/`DELETE`; retention prunes only `ephemeral/`. `human_file` is
  the seventh console audit action. Only a shell session can read the path.
- **Model-declared artifacts via `outputs/artifacts.json`.** The optional `record_artifact` is
  a model-written manifest, not an MCP tool or new binary (the toolhost has no workspace
  mount): `{"version":1,"artifacts":[{"path":"outputs/report.md","title":"Final report"}]}`.
  Declared paths under `outputs/` replace the convention `from: "outputs"` row (declared title
  wins); elsewhere they add `from: "declared"` snapshots; same-sha reuses the id, changed sha
  replaces, undeclared paths stay as history. Malformed/missing/non-regular/symlink/outside/
  duplicate entries and the manifest are skipped; manifest capped at 256 KiB, declared entries
  at `LIMES_MAX_ARTIFACTS`; a declared file over `LIMES_MAX_ARTIFACT_BYTES` fails with
  `too_large: artifact "<path>" …`. Snapshot bytes stay under `files/<session>/artifacts/`;
  the manifest is model-authored input, snapshot rows/bytes host-owned facts; `outputs/` and
  pin still work without it.
- **Schema v2.** `human_files` is added and `artifacts.from` widened to
  `outputs|pinned|declared` via a v1→v2 migration preserving rows; a fresh DB ends at v2, an
  older console refuses v2, the importer is unchanged. Backups include the human channel
  (`human/` or the K8s claim) alongside `console.db`, `files/`, `workspaces/`, `sessions/`.
- **Evidence and pending.** `console/db`, launcher, server and UI wire tests cover migration,
  human-file attach/list/limits/audit, manifest snapshot semantics and UI flows; golden stays
  43; the container smoke attaches a human file, asserts the mock agent reads it and declares
  `outputs/report.md` (`from: "declared"`), plus `human_file` audit and persistence;
  K8s/deploy tests stay 110; no live Docker/Podman/Kubernetes run recorded. Pending: P1b
  (below), P2 (v0.20.0), MCP `record_artifact` call form, workspace-files capability, P3 and
  Phase 2/3.
## Git sources, Projects, patch export and push: P1b (2026-12-21)
The last ADR 0031 phase shipped the same day alongside schema v3 (ADR 0031 P1b update; ADR
0032 schema v3 update), adding repository sources, Projects, patch export and person-initiated
push; five imports, host/WIT, gateway and toolhost are unchanged. Design detail is in
[ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md) and
[local-first](local-first.md#files-and-outputs); coverage is in
[verification](verification.md).

- **Git source (repo mode).** `POST /api/sessions` takes one
  `sources:[{kind:"git", url, ref?}]` or `project_id`; one source mode per session (uploads,
  one repo or one project; mixed/project+sources 400). It is a shell session (`allow_shell:
  true`, explicit **Run commands**), needs the files capability and, on K8s, the shared claim.
  The repo is cloned at `<home>/workspaces/<session>/` including `.git` (copied to the work
  copy, excluded from `workspace.diff`); the DB stores one Git row (`url`, `ref?`, 40-hex
  `commit`) and `file_sessions.mode="repo"`. `git` is a console-image control-plane dependency.
  URLs are `https`/`http`/`file` only; refs are branch/tag (`--depth 1`) or 7–40 hex commit
  (full clone, detached); clone timeout 120 s; seed cap `LIMES_MAX_SESSION_SOURCE_BYTES`
  (128 MiB incl. `.git`). The token is console-side only (`LIMES_GIT_TOKEN` →
  `LIMES_GIT_TOKEN_FILE` → config-dir `git.token` sibling of `LIMES_PROVIDER_KEY_FILE`, `0600` →
  anonymous; `LIMES_GIT_USERNAME` defaults to `x-access-token`); it reaches only the `git`
  child env, never argv/logs/DB/sources/launch records/gateway/agent env, with redacted errors
  and `LIMES_GIT_TOKEN[_FILE]` filtered from session children. A Git source's `…/content`
  route is 400.
- **Projects.** Persistent `{id, name, repo_url, ref?, instructions}` rows in `console.db`
  (`projects`, `prj_<24 hex>`) via `/api/projects` (Projects view lists/creates/deletes/uses;
  no edit form); a `project_id` session clones the project's repo/ref into its own seed and
  records `project_id` in the launch record (not a DB FK). Non-empty instructions become
  `<home>/human/<session>/project.md` (`0644`/`0755`, read-only `/human/project.md`; on K8s
  visible only with the shared human claim — the session still starts without it):
  operator-authored input, not prompt-injected. No live/shared checkout; deleting a project
  removes only the row and leaves sessions, seeds, `project.md` and remote branches untouched.
- **Export and push.** `GET/HEAD …/export/patch` returns `workspace.diff` as
  `limes-<id>.patch` (`text/plain; charset=utf-8`, attachment, `nosniff`; 404 only before the
  diff is written; a finished no-change session returns 200 with an empty body/attachment from
  both `/diff` and `/export/patch`; unaudited; not `git format-patch`; zip future). `POST
  …/push {branch?}` is a person action on a finished repo session: stage in
  `ephemeral/<session>/work`, commit if staged (author `Limes <agent@localhost>`, message
  `limes: session <id>`), and push `HEAD:refs/heads/<branch>` without force (default
  `limes/<session>`; 120 s; same token/env/redaction); 409 for no Git source, running, missing
  work copy, no changes beyond base (no remote branch created) or remote failure; 400 for bad
  body/branch; `git_push` is the audit action. The seed, diff and source row stay unchanged. No
  PR/`gh`, force push, SSH, GitHub App auth or model-initiated push.
- **Schema v3 and audit.** `sources` gains nullable `url`/`ref`/`commit`; `file_sessions` is
  rebuilt for `mode='repo'`; `projects` is created; v2→v3 preserves rows; older console refuses
  v3; importer unchanged. `console_audit` has eleven actions (adds `git_push`,
  `project_create`, `project_update`, `project_delete`). Backups include `projects`/Git rows,
  repo seeds, `project.md`, snapshots and session records; pushed branches live in the remote
  and `git.token` is separate.
- **Evidence and after P1b.** `console/db`, launcher, server and UI tests cover schema
  v3/Projects, token/URL/ref/branch validation, clone/push, `project.md`, `/api/projects`,
  `/export/patch`, `/push`, the eleven audit actions and the UI flows; golden stays 43
  (`project_id` omitted when absent); the container smoke runs a bare-repo repo session,
  exports/pushes, a project session with `project.md`, and asserts DB v3, audit rows and
  persistence after `down`; no live Docker/Podman/Kubernetes run is recorded
  ([verification](verification.md)). P2 shipped in v0.20.0
  ([P2 section](#v0200--local-host-bridge-p2)); P3 connectors remain; future: PR/`gh`, SSH
  remotes, force push, zip, live/shared checkouts, multi-repo, GitHub App auth, a tool-first
  workspace-files capability; Phase 2/3 remain trigger-based ([What is next](#what-is-next)).
## v0.18.0 — session file I/O, the SQLite control plane, and Git/Projects
The 2026-12-21 release closes the session-file and control-plane work and adds Git and
Projects; full notes and verification: [release notes](releases/v0.18.0.md), detail above.
**Shipped:**
P0/P0.1/P1a/P1b ([sources](#session-file-io-sources-workspace-artifacts-2026-12-21),
[P1a](#human-files-declared-artifacts-and-schema-v2-p1a-2026-12-21),
[P1b](#git-sources-projects-patch-export-and-push-p1b-2026-12-21)); SQLite Phase 1
`console.db` schema v3 (v4 adds tool tables) with the eleven-action audit trail and legacy
JSONL/JSON import ([Phase 1](#sqlite-wal-control-plane-store-phase-1-consoledb-2026-12-21),
[ADR 0032](adr/0032-sqlite-wal-control-plane-store.md)); `git` in the console image
(control-plane only), `/config/git.token` bootstrap, K8s shared claim for file/repo/Project
seeds and human claim for human files/messages (`project.md` only when shared; no separate
human-claim 501). Golden stays 43; the container smoke proves files, human-file,
declared-artifact and repo/patch/push/Project paths; counts in the
[release notes](releases/v0.18.0.md#verification).
## v0.19.0 — model-proposed tool sedimentation (Phase 1)
The 2026-12-22 release adds the **model-proposed tool path**: a model proposes a
tool artifact it built and tested, the console validates it, and the operator grants or denies
capabilities. Full notes and verification: [release notes](releases/v0.19.0.md); operator
detail in
[mcp.md](mcp.md#model-proposed-tools-adr-0033-phase-1),
[local-first](local-first.md#tools-wasm-tool-artifacts) and
[operations](operations.md#the-wasm-tool-loop-build-serve-register-call); decision
[ADR 0033](adr/0033-model-proposed-tool-sedimentation.md).

- **Model proposes; environment validates.** `tool.propose` is an MCP tool on the
  console-synthesized `limes_control` server via `limes-mcp → gateway → console` (`POST /mcp`,
  internal bearer + `x-limes-session-id`; JSON-RPC) — not a sixth import, not automatic
  capture, not a `reusable` flag. The console validates manifest, digest, sizes (256 KiB
  manifest / 32 MiB Wasm), path/symlinks and the full permission grammar, storing host-owned
  candidates under `<home>/tools/candidates/` (quotas 200 live / 64 pending).
- **Grants are the operator's action.** Empty-permission pure-compute tools auto-activate
  (`session` scope by default; `LIMES_TOOL_AUTO_GLOBAL=1` allows `shared`); anything requesting
  a capability or an unknown permission key stays pending until the operator grants the
  requested set in full via `GET,HEAD /api/tool-proposals` and `POST
  /api/tool-proposals/{id}/grant|reject|revoke` (all 200 `{"tool":view}`). The model cannot
  self-grant, widen scope, choose a session, edit rows or the registry; the operator's action
  is a capability/safety decision, not a judgment on whether the abstraction is worth keeping.
- **Serving once, without a DB in the toolhost.** The operator pre-provisions
  `limes-toolhost serve --tools-dir <home>/tools/active` once; it serves each active tool at
  `/mcp/<name>` (unknown 404; wrong `params.name` `-32602`; `POST /mcp` serves all valid tools
  for debug/compat) and hot-reloads, with no DB, compiler or key. The console materializes
  atomic active directories and removes them on revoke; `LIMES_TOOLHOST_URL` makes active
  tools catalog servers `limes_tool_<name>` (`served:false` and not callable without it). The
  manual `register`/manifest path and external MCP servers are unchanged.
- **Catalog and DB v4.** Per-session catalogs are `<home>/mcp/catalogs/<session>.json` (global
  `mcp/catalog.json` stays the default), rewritten at startup, session create, every control
  change and lease/policy; the agent's `LIMES_MCP_CATALOG` points at its own file.
  `console.db` gains **schema v4**: `tools`, `tool_builds`, `capability_grants` and append-only
  `control_events` (six actions, separate from the eleven `console_audit` actions); v3→v4
  migrates on open preserving rows, and an older console refuses v4. The console is the only
  DB writer; the gateway adds `x-limes-session-id` only for the `limes_control` lease; `GET
  /api/tools` remains the operator-registry artifact view.
- **Deployment and verification.** Local: toolhost on `limes-console-net` with the active dir
  mounted read-only and `--tools-dir`; K8s: optional
  [`deploy/toolhost-k8s.example.yaml`](../deploy/toolhost-k8s.example.yaml) mounting the console
  state PVC read-only (single-node Phase 1); `start` forwards `LIMES_TOOLHOST_URL`,
  `LIMES_TOOL_AUTO_GLOBAL` and `LIMES_TOOL_PROPOSALS` (Windows `up` now forwards the same set).
  Totals, console/UI breakdown and tool-loop/deploy evidence:
  [release notes](releases/v0.19.0.md#verification); aggregate counts: README and
  [verification](verification.md).
## v0.19.1 — tool approvals UI
The 2026-12-22 follow-up adds the operator **Proposals** view for the Phase 1 model-proposed
tool path. It is UI-only: no schema, API, backend, env or toolhost change; `console.db` stays
schema v4. Full notes and verification: [release notes](releases/v0.19.1.md); operator
detail in
[mcp.md](mcp.md#model-proposed-tools-adr-0033-phase-1),
[local-first](local-first.md#tools-wasm-tool-artifacts) and [ui/README.md](../ui/README.md);
the ADR update is [ADR 0033](adr/0033-model-proposed-tool-sedimentation.md).

- **Separate operation view.** Sidebar **Proposals** (`#proposals-toggle`, after Tools/Projects)
  opens `#proposals-view` ("Tool proposals"), separate from the read-only **Tools artifacts**
  panel (`#tools-view` / `GET /api/tools`, unchanged). It fetches `/api/tool-proposals` lazily
  on open/refresh, closes Tools/Files/Projects when opened (and is closed by them or by
  selecting a session), and does nothing on open; no proposals polling, no auto-grant.
- **Facts, then capability actions.** Cards show name/version, status, proposing session,
  requested capabilities (`none (pure compute)` under the full grammar), validation presence,
  created/activated/revoked times, and active **Served** / **Not served** facts. Pending cards
  offer scoped **Grant capabilities** (`session` default; `shared` allowed) or **Reject**
  (optional reason); active cards offer **Revoke**; rejected/revoked cards are read-only.
  Errors keep the card/scope/reason and show the API sentence, a 401 returns to the token
  form, in-flight actions disable controls, and drafts survive refresh/reloads.
- **Freehand unchanged.** The view is operator-only, shows facts, and offers only
  grant/reject/revoke; the hint states the operator grants capabilities and safety, not whether
  the abstraction is worth keeping. No ranking, recommendation, quality score, auto-grant, edit
  form, bulk approval or auto-selected/injected tool.
- **Verification.** Shell-check total unchanged from the previous release; 252 Rust tests and
  a MoonBit test total of **651** (including **62** UI js tests and **862** wire assertions), golden 43,
  ADRs 33; the existing 714 UI assertions stay green and `build/ui/app.js` builds at 991,433 B.
  Console 411 breakdown and tool-loop/deploy evidence:
  [release notes](releases/v0.19.1.md#verification).
## v0.19.2 — frontend: Luna CSS Style API pilot and static styles
The 2026-12-22 follow-up is a **UI-only styling refactor**: no behaviour, API, backend, DB,
env, DOM id, marker class, copy or policy change (`console.db` stays schema v4). Full notes
and verification: [release notes](releases/v0.19.2.md); UI implementation in
[ui/README.md](../ui/README.md), CSS architecture in
[development](development.md#ui-and-css-development).

- **Luna CSS Style API pilot for Proposals.** `ui/src/styles.mbt` declares 33 top-level
  immutable `@css.Style` values; `ui/src/proposals.mbt` keeps every existing marker class and
  appends generated atomic classes, with dynamic variants via `.when`. One deterministic sheet
  (`luna_css()` = `@css.stylesheet(luna_styles())`) is injected once at startup as `<style
  id="luna-css">`; `ui/src/moon.pkg` imports `mizchi/luna/x/css`.
- **Static legacy CSS.** The hand-written Proposals block and responsive rules were removed
  from `ui/site/index.html`; the 106 file/Projects/human/git rules formerly returned by
  `files_css()` moved verbatim into the page shell as one static block; `files_css()`,
  `install_files_styles()` and `<style id="files-styles">` were deleted. All legacy CSS is
  static from first paint; no runtime-injected legacy styles remain.
- **Tradeoffs, measured.** `build/ui/app.js` 991,433 → **1,109,975 B** (+118,542 B);
  `build/ui/index.html` 17,456 → **23,201 B** (+5,745 B: −3,700 proposal block, +9,315 moved
  CSS); generated `#luna-css` **2,665 B** (90 atomic rules + 5 media blocks). A local
  `luna css compile` experiment (Node 24 CLI + static `luna.css`) reached ~1,065,262 B,
  recovering only ~45 KB, and was deliberately not adopted.
- **Freehand unchanged.** Style-only: facts, actions, copy, operator-only scope and the
  no-ranking/no-auto-grant/no-auto-selection boundary are untouched; no new data, capability,
  policy or model-visible change.
- **Verification.** Shell-check total unchanged; 252 Rust tests and a MoonBit test total of **656**
  (including **67** UI js tests and **910** wire assertions; +5 styles tests / +48 CSS
  assertions, existing 862 green), golden 43, ADRs 33, tool-loop 289, deploy 120;
  backend/DB/API unchanged. Full detail is in the
  [release notes](releases/v0.19.2.md#verification).

## v0.19.3 — faster CI/release + all views on Luna CSS
The 2026-12-22 follow-up has two independent tracks and changes no runtime behaviour:
CI/release wall-time optimization, and completion of the Luna CSS Style API migration started
in v0.19.2. Full notes, timings, coverage map, validation findings and verification:
[release notes](releases/v0.19.3.md); UI architecture in
[ui/README.md](../ui/README.md#css-architecture-v0193); the CI/release maps are in
[development](development.md#ci-and-release-workflows).

- **Tags run only `release.yml`.** `ci.yml` triggers on main/PR/dispatch with parallel `test`,
  `ui`, `integration` and `packaging`; release splits into `verify`, `artifacts`, `integration`
  and `publish` (`needs` all three; nothing publishes until they pass). Baseline: CI `test`
  1147 s (~19m07), `packaging` 428 s; release `publish` 1088 s (~18m08); a tag ran both CI and
  release. Final branch dispatch: CI `test` ~10m54, `ui` ~1m53, `integration` ~3m24,
  `packaging` ~7m17; release `verify` ~9m32, `artifacts` ~5m27, `integration` ~3m53, `publish`
  62 s (no push); release wall ~10m34. Every check is preserved and redistributed; the
  coverage map: [release notes](releases/v0.19.3.md#verification) and
  [verification](verification.md). Dev-only images
  (toolhost, code-moonbit builder), the slim console variant and `just bindings` remain main/PR CI
  checks; a tag relies on main CI at the same commit. Branch/tag-protection contexts change
  (`ci` no longer runs on tags). Validation findings: the new `publish` job lacked `just`
  (commit `38ef57e`), and the concurrency overlap margin was widened to 2.5 s commands / 4.5 s
  ceiling (commit `1dffbb3`; queued >5 s, overlapping ~3.1–3.3 s; property unchanged).
- **All views on the Luna CSS Style API.** `ui/site/index.html` is a **1,831 B** base/token
  layer only (11 selectors / 39 declarations; no view selector, `@media` or keyframe); every
  view is declared in `styles.mbt` (911 lines: shared + Proposals + sheet), `shell_styles.mbt`
  (1,354 lines) and `files_styles.mbt` (1,389 lines) — **225** top-level `@css.Style` values /
  **199** class helpers, marker classes first + atoms, `.when` state variants, one generated
  `#luna-css` sheet (**8,219 B**, 276 atomic rules, 19 media blocks: 11×900px, 8×520px).
  Mapping: 271 unique old declarations / 252 rule blocks → 239 generated + 39 base (7
  overlap, 0 unaccounted); 245 old selectors mapped. `styles_migration_wbtest.mbt` (+6 tests)
  asserts the old-declaration manifest, helper→atom wiring, variants and purity; the wire
  test is 910 → **1,131** (+221; 904 old labels unchanged, 6 retargeted); js package tests
  67 → **73**. `build/ui/app.js` 1,109,975 → **1,248,737 B** (+138,762 B; +257,304 B vs
  v0.19.1); `index.html` 23,201 → 1,831 B. Future work: optional static compile/precompile
  (Node 24), JS minification/code-splitting, Playwright, further style-runtime trimming.
- **Freehand unchanged.** Style-only UI refactor and build/publish plumbing: no new
  capability, data, policy, route, env or DB change; Proposals remains facts plus
  grant/reject/revoke; no model-visible change.
- **Verification.** Shell-check total unchanged; 252 Rust tests, a MoonBit test total of **662** (wasm
  116, js 73, native 473), UI 73 js tests / 1,131 wire assertions, golden 43, ADRs 33,
  tool-loop 289, deploy 120; backend/DB/API unchanged (schema v4). Branch dispatch measured;
  the final main/tag run gates the release. Detail:
  [release notes](releases/v0.19.3.md#verification).

**Future, non-blocking UI/CI follow-ups** ([What is next](#what-is-next)): static
compile/precompile (Node 24), JS minification, Playwright, style-runtime trimming; update
branch/tag protection for the new job names; optionally tune caches. None gates this release.
## v0.20.0 — local host bridge (P2)
The 2026-12-22 release ships **P2** of [ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md),
built on **v0.19.3** (its tags-run-only-`release.yml` CI/release map and all-Luna CSS
architecture carry forward): the **local-only host bridge** for **Open a folder…** and
**Save to folder…**, with the contract in
[ADR 0034](adr/0034-local-host-bridge.md). Full notes and verification: [release notes](releases/v0.20.0.md);
person guide [local-first](local-first.md#the-local-host-bridge-p2-open-a-folder--save-to-folder),
service view [operations](operations.md#local-host-bridge), UI
[ui/README.md](../ui/README.md). It is local to the host entries and **does not change the
session contract**: `console.db` stays v4, the eleven audit actions stay, golden stays 43
cases, K8s/remote keep `host_bridge: null`.

- **Loopback bridge in the host entries.** Linux `limes-console` gains `bridge` and
  `start`/`down`; Windows `tools/limes-launcher` gains a detached bridge child (`bridge`,
  standard-library Node) because `up` returns after health. Both bind `127.0.0.1:<ephemeral>`
  with a fresh 64-hex token, per-start state file `<home>/host-bridge.json` (`0600`,
  `{pid,url,origins,started_at}`, never the token) and CORS/Origin/Host/Bearer checks.
  `start`/`up` pass `LIMES_HOST_BRIDGE_URL`/`_TOKEN` to the console container only when the
  bridge came up; `GET /api/host` returns `host_bridge: {"url","token"} | null`, and
  `/api/health`, logs, DB and audit never carry it. A failed bridge only warns; `down` stops
  it even when the console container is absent.
- **Native picker, opaque grants, no browser path.** `POST /grants` opens a host-owned picker
  (Linux `zenity`/`kdialog` or `--picker`/`LIMES_HOST_BRIDGE_PICKER`; Windows PowerShell
  `FolderBrowserDialog`); a `path`/`root` field is refused, cancel is a no-op, no picker is
  `503`, and grants are in-memory (max 64, oldest evicted; a restart drops them). The browser
  only gets an opaque grant, a display name and a summary — never an absolute path.
- **Open a folder…** — deterministic walk with the VCS/build and secret skip rules (always
  skipped, no override; symlinks/non-regular/unreadable listed and never followed), limits
  (`LIMES_HOST_BRIDGE_MAX_FILES` 200 / `_MAX_BYTES` 128 MiB / `_MAX_FILE_BYTES` 32 MiB; `413`
  before a grant), SHA-256 manifest, summary + skipped list, explicit **Snapshot N files**
  confirm, then per-file staging through the existing `POST /api/uploads`/`PUT …/content`
  path under relative names. Run-commands consent, Create, limits and rollback are unchanged.
  Reads re-verify size/SHA-256 and return `409` if a file changed since the snapshot.
- **Save to folder…** — artifacts (default checked) and changed workspace files (default
  unchecked) → picker destination → bridge `plan` (overwrites / changed-since-snapshot /
  `requires_confirmation`) → explicit **Overwrite and save** when needed → atomic temp+fsync+
  rename writes with relative paths preserved. Destination files are never auto-overwritten;
  symlink/parent/traversal checks apply; export does not apply snapshot skip rules; a `409`
  re-plans instead of retrying blindly. Artifact bytes are fetched through the existing
  audited download route; bridge writes are not console audit rows.
- **P2 panels on the Luna CSS architecture.** The panels are declared through the
  **Luna CSS Style API** in `ui/src/bridge_styles.mbt` (24 `@css.Style` values / 27 class
  helpers, in `bridge_styles()`/`luna_styles()`); `ui/site/index.html` stays the 1,831 B
  base/token layer only and one generated `#luna-css` sheet covers every view, including the
  P2 `.save-check` selected variant and 520px rules.
- **Freehand unchanged.** No model tool, prompt, policy or auto-curation; the person's picker
  choice is the only authority, folder paths/skipped secrets/destination names never reach the
  model, and the model sees the same workspace/artifacts/diff. No host mounts, live sync,
  secret-include override, arbitrary path, Git via bridge, zip, Windows CI picker test or
  persisted folder path. See [limitations](limitations.md#local-host-bridge-p2).
- **Verification.** Six layers — `console/src` bridge/picker/walk/grant/start/down tests
  (72→89); `console/core`+`console/server` `/api/host` (60→67, 66→67); Node `bridge.test.mjs` +
  launcher (**114** tests, 114 pass); `tests/host_bridge_tests.sh` (`just bridge-test`, **382**
  assertions, in `just check` → CI `test` + release `verify`); the container smoke's
  `host_bridge` lifecycle (CI `packaging` + release `publish`); and UI js/wire Open a folder /
  Save to folder flows. **Verification (v0.20.0):** shell suites totalled **1825** (v0.19.3's
  1441 + 382 bridge-test + 2 deploy; deploy 122, tool-loop 289), 252 Rust tests, MoonBit suites
  **698** (wasm 116 / js **84** / native **498**; v0.19.3: 662 = 116/73/473; console total
  **436**), UI **84** js tests / **1,297** wire assertions (was **73** / **1,131**; +11 / +166,
  existing 1,131 green), `build/ui/app.js` **1,423,796 B** (+175,059 B; `index.html` stays
  1,831 B), golden **43/43**, **34** ADRs. Detail: [release notes](releases/v0.20.0.md#verification) and
  [verification](verification.md#the-local-host-bridge-p2).
## v0.21.0 — person, not operator: console-managed registries, secrets, skills and toolhost
The 2026-12-23 release ships [ADR 0035](adr/0035-person-console-registries-and-toolhost.md),
built on **v0.20.0**: the console becomes the single person's control plane for providers,
MCP servers, skills, secrets and the local toolhost, and the separate "operator" role
disappears. Full notes and verification: [release notes](releases/v0.21.0.md);
person guide [local-first](local-first.md), [operations](operations.md), [mcp](mcp.md);
[console/README.md](../console/README.md). Earlier entries in this history use "operator",
the word current at the time; ADR 0035 renames the one principal to **person** and changes
current docs/UI/audit labels, while historical ADRs and release notes keep their wording.

- **One principal: person.** `LIMES_PERSON_LABEL` (default `person`) labels the person on
  owner, audit and gateway-ledger fields; `LIMES_CONSOLE_TOKEN_USER`/`operator` are removed.
  No RBAC; one shared bearer token, owner fields are attribution.
- **`console.db` schema v5.** Seven new tables: `providers`, `provider_sessions`,
  `mcp_servers`, `mcp_server_sessions`, `skills`, `secrets` (metadata + fingerprint only) and
  singleton `toolhost`. v4→v5 creates them empty; fresh DB ends at v5; no import from the
  removed operator registry files.
- **Console-owned secret store.** Write-only values live in `<secrets_dir>/<sec_<24hex>>`
  (`0600`, dir `0700`; local `/config/secrets`), outside `$LIMES_HOME`; DB/audit/catalogs
  carry only `credential_ref` ids. Provider/MCP create/update takes inline
  `credential:{label?,value}` or an existing `credential_ref`; `DELETE /api/secrets/{id}`
  refuses while referenced. `setup`/`start` no longer require or write `provider.key`; the
  local gateway always leases; `serve` starts without a provider and lease requests fail
  clearly until one is configured. Legacy gateway env keys stay only for console-less
  Compose/manual gateway deployments.
- **Person APIs and views.** **Providers**, **MCP**, **Skills**, **Toolhost**, **Secrets** and
  **Retention** views beside **Proposals** (person capability consent; no ranking/auto-grant);
  APIs `/api/providers`, `/api/mcp-servers`, `/api/secrets`, `/api/skills`, `/api/toolhost`,
  `/api/retention` with CRUD/default/per-session override (`GET,PUT
  /api/sessions/{id}/provider`)/allowlists. MCP servers may be stored with `tools: []` (the
  person supplies the list; no console-side discovery probe); provider/MCP forms share the
  credential modes `keep`/`new`/`existing`/`clear` (write-only values, metadata-only secret
  picker and Secrets view), and the provider form exposes `enabled`/`api_tags`/
  `anthropic_version`. The shell is mounted once and updated fine-grained via
  `ui/src/components.mbt` (no root whole-page `render_to`); the session detail carries the
  provider read/set/clear control. The post-release UI/API follow-ups landed on main after the
  v0.21.0 tag; see [release notes](releases/v0.21.0.md#post-release-follow-ups-on-main).
  Effective MCP control is DB servers + active DB tools + `limes_control`; catalogs remain
  derived files; `/api/tools` stays the read-only artifact view; `/api/tool-proposals` keeps
  DB tools.
- **Skills from Git.** `POST /api/skills/import {url, ref?, name?}` clones one repo, validates
  `SKILL.md` packages, copies them under `<home>/skills/<name>/` and records metadata +
  commit + manifest SHA-256; delete removes row and directory. Local/socket sessions mount
  `<home>/skills` read-only at `/skills`; the host still indexes once per run and only points
  at the index. No prompt injection or model write path.
- **Toolhost from a dedicated image, managed locally.** Release publishes
  `ghcr.io/xudaotutou/limes-toolhost` (local dev tag `limes-toolhost:dev`; same
  `Containerfile.toolhost`: `limes-toolhost` + `moonrun`, no DB/compiler/key). The console's
  socket launcher starts/stops/restarts the `limes-toolhost` container on `limes-console-net`
  (`<host_home>/tools/active:/tools:ro`, `serve --tools-dir /tools --listen
  0.0.0.0:19876`, no host port, console-owned labels), reports status at `GET /api/toolhost`
  and in the **Toolhost** view, and `down` stops it. `LIMES_TOOLHOST_URL` is only an external
  override (mode `external`); a missing image is a soft `failed` with a build hint and active
  tools stay `served:false`. **K8s toolhost lifecycle and skill delivery are out of scope**
  this iteration; the K8s example and its pre-v0.21 shape stay.
- **24 audit actions.** The eleven session/file actions stay; `provider_create`/`update`/
  `delete`, `mcp_server_create`/`update`/`delete`, `skill_import`/`delete`, `secret_set`/
  `delete`, `toolhost_start`/`stop`/`restart` are appended to `console_audit`; rows record the
  action/person, never a secret value.
- **Cross-platform parity.** Linux `start` and Windows/Kiri `up` no longer mount
  registry/secrets or check `provider.key`; both mount `<config>/secrets` rw into the console
  only and forward `LIMES_PERSON_LABEL`/`LIMES_TOOLHOST_IMAGE` (the later local-first closure
  pass added quotas/retention/file limits/toolhost knobs, `LIMES_LAUNCHER_USER`, fixed audit
  path and `SELINUX=off`; [kiri-local](kiri-local.md)). The managed toolhost and skills are
  console-side on both.
- **Limits this iteration.** No v4 file-registry migration, no multi-user/RBAC, no secret
  reveal/history, no MCP server discovery, no OAuth refresh-token custody, no K8s toolhost/
  skills management, no prompt injection or auto-selection of skills. See
  [limitations](limitations.md#runtime-loop-and-sandbox).
- **Verification.** ADR 0035 adds registry/secret/skill/toolhost tests across `console/db`,
  `console/launcher`, `console/core`, `console/server`, `ui/` and the shell suites
  (`provider_lease_tests.sh`, `mcp_console_tests.sh`, `tool_loop_tests.sh`,
  `tool_artifact_tests.sh`); the container smoke now starts with no `provider.key`, checks the
  `/config/secrets` mount, schema v5 tables, the managed `limes-toolhost` container, skills
  mount and the person registries. Totals at the v0.21.0 tag are in its
  [release notes](releases/v0.21.0.md#verification); see [verification](verification.md) and
  the [v0.21.1 notes](releases/v0.21.1.md).

## v0.21.1 — person-flow closure patch

**2026-12-24.** Patch on [v0.21.0](#v0210--person-not-operator-console-managed-registries-secrets-skills-and-toolhost);
schema stays v5 (no migration). See [release notes](releases/v0.21.1.md) and
[verification](verification.md).

- **Pre-launch provider choice.** `POST /api/sessions` accepts an optional `provider`
  (enabled provider; unknown 404, disabled 409, blank 400). The console writes the
  `provider_sessions` override before launch so the gateway's first lease uses it; a failed
  start removes it, and a plain create clears any stale row. The New-session form has an
  optional **Provider** select filled from enabled providers.
- **Closure fixes found by audit.** `/api/tool-proposals` `served` follows the managed
  toolhost; duplicate enabled `artifact.name` is refused at create/update; disabled providers
  cannot be overridden and disabling clears overrides (`GET` reports `null`); provider update
  is partial; MCP form edits **Artifact JSON**; failed override reads offer Retry; the
  `serve` secret-store default moved outside home to the sibling `<home>.secrets`; managed
  toolhost start replaces a stale owned container when image/network changed; inline
  credentials audit `secret_set`; skill imports preflight targets/clean staging and the host
  skips dot directories; registry URLs require a host.
- **Post-tag UI/API follow-ups included.** Secrets and Retention views, shared credential
  modes (`keep`/`new`/`existing`/`clear`), provider `enabled`/`api_tags`/
  `anthropic_version`, the session-detail Provider control (`GET,PUT
  /api/sessions/{id}/provider`) and one-time/fine-grained rendering.
- **Verification.** Totals at the v0.21.1 tag are in its [release notes](releases/v0.21.1.md#verification);
  current totals are in [v0.21.2](#v0212--mcp-tool-discovery) below.

## Post-v0.21.2 on main — audit detail, K8s secrets, Proposals alerts and secret health

**2026-12-25.** On main after the [v0.21.2](#v0212--mcp-tool-discovery) tag; no new tag yet.
Schema **v6** (ADR 0036). [verification](verification.md), [limitations](limitations.md).

- **Audit target detail and read API (ADR 0036).** `console_audit.detail` (JSON object string,
  never a secret value) names the provider/MCP/skill/secret/toolhost target; MCP discovery is
  `source:"discover"` and manual updates `source:"api"` (unknown-server discovery 404 audited
  false too); `POST /provider/default` is `source:"default"`, a session provider override
  records `{"provider":name|null}`, skills record `skill_update {"name","enabled"}` (25
  actions), and inline credential failures / unknown secret deletes are audited false;
  `GET,HEAD /api/audit?limit=&before=` returns newest-first events with `next_before`, default
  100 / max 500, authenticated like every `/api/*` route. Schema v5→v6 is one `ALTER TABLE`,
  rows preserved; older consoles refuse a v6 DB. No browser Audit view yet.
- **K8s provider lease and secret store.** `validate_k8s_settings` accepts lease-only config
  (no key Secret required); a configured key source under lease is ignored with a startup
  warning. `deploy/console.yaml` adds the `limes-console-secrets` RWO PVC at `/config/secrets`
  (`LIMES_CONSOLE_SECRETS_DIR`), mounted console-only and owned/chmodded to `1000:1000` `0700`
  by the `limes-console-secrets-perms` init container. `LIMES_LAUNCHER_KEY_SECRET` is an
  `optional: true` secretKeyRef, so lease-only installs need no `limes-credentials` Secret;
  key mode still requires it. Back it up with `console.db`. K8s toolhost lifecycle/skill
  delivery stay out of scope.
- **Proposals discoverability.** The sidebar **Proposals** button shows a pending count badge
  and `aria-label` while pending proposals exist and the view is closed (the session-list poll
  refreshes it; the proposal list is never refetched while the view is open). Opening,
  in-view **Refresh** and successful actions refresh `GET /api/toolhost` before the list (and
  an open waits for an in-flight refresh), so `served` stays current while the view is open.
- **Secret-file health and one read validation.** `GET /api/secrets` adds `available`/`problem`;
  provider/MCP views add `credential_health`; the UI shows "set (value file missing)" and
  "value file: missing" instead of claiming "set" after a DB-only restore. Provider/MCP leases,
  MCP discovery and the health checks share the core secret read path (id shape, no symlink,
  regular file); no secret value appears in an error, and the stable missing/invalid-id/symlink/
  non-regular/no-dir errors omit the secret-file path (some underlying `x/fs` errors may include
  the operation path and directory-setup errors quote `<secrets_dir>`). (Since wave 3 the read/health file I/O
  is `console/durable/secrets.mbt` behind core's `SecretReadPort`; core's `secrets.mbt` keeps the
  pure id shape and the port; since wave 5 that module is also the sole secret-value
  writer/deleter, and `console/launcher/secrets.mbt` is gone.)
- **Skills lifecycle and atomicity.** `PUT /api/skills/{name} {enabled}` disables by moving the
  bytes to the hidden `.disabled-<name>` directory the host scan skips (enable moves them
  back); a re-import replaces/re-enables; **Update** prefills the import form. Multi-skill
  import backs up existing directories/rows and rolls back earlier skills on a later failure;
  delete stages directories hidden, deletes the row, restores on DB failure and only then
  removes the staged bytes. Staging cleanup (`cleanup_skill_stages` was removing the manifest
  hash instead of the stage path) is fixed.
- **Core-loop closure pass.** Console continuation recovers grants, model, spend ceiling and
  `project_id`; `workspace.diff` deletion hunks + standard headers + file modes (git-apply
  checked) fix real-diff Save-to-folder candidates; `limes watch` no longer loses the tail when
  timeline `seq` renumbers; K8s pre-creates `workspaces/<session>` for plain state-PVC sessions; Kiri deploy
  pins the init container image; skill delete-while-editing and a skill named `import` are fixed.
- **Local-first platform closure (Windows/Kiri + macOS + Linux).** Windows/Kiri `up` forwards
  the full console env set, pro-by-default checks both console and session images, defaults
  state to `<WSL home>/.limes`, refuses DrvFs state and unsafe WSL roots, `chmod 700`s WSL
  secrets, stops a bridge before Docker on `down` (even when Kiri is down/default-state) and
  maps WSL bridge state without a silent `default` distro; Linux `start` now branches rootless
  vs rootful Podman (keep-id only rootless, gateway gets keep-id too), gives non-root Kiri
  group `0`, labels/refuses foreign networks, escalates stubborn bridges to SIGKILL and refuses
  `$HOME`/`/`/`/root`/`/tmp` as state. **macOS** gains a Node host entry on Docker
  Desktop/OrbStack/Colima: Unix-socket transport, VM-side daemon bind + host socket split,
  named state volume (`limes-console-state`) for WAL, root console + `LIMES_LAUNCHER_USER`
  sessions, host config/secrets, `osascript` picker and browser open, env parity, `down`
  bridge-before-Docker. Live Windows/Kiri/macOS runs remain unverified.
- **Still open from the audit:** console-launched sessions run only the minimal root loop and
  cannot select harnesses, sub-agents or sandbox settings; providers have no default model;
  stable timeline ids (both clients reconcile by content today); narrow create/update/discovery
  races; some post-mutation re-read audit failures; a browser Audit view and filters; and real
  external MCP/Windows/K8s runs (declared coverage gaps). Managed-toolhost durable idempotency
  state and the storage-layer Phase 1 slices landed on 2026-12-27 — see
  [storage layers](#storage-layers-durable-facts-and-the-sqlite-control-plane-2026-12-27).

## Storage layers: durable facts and the SQLite control plane (2026-12-27)

**2026-12-27.** Post-v0.21.2 on main; no new tag yet. [ADR 0037](adr/0037-durable-and-sqlite-layers.md),
[architecture](architecture.md#storage-layers-durable-facts-and-the-sqlite-control-plane),
[limitations](limitations.md), [verification](verification.md).

The storage-layering decision shipped in six waves on main; it adds no DB, schema version or WIT
import. **Wave 1 (Phase 1)** closes the worst leaks and makes the remaining debt measurable;
**wave 2 (Phase 2 read model + Phase 3 repository layer)** adds `console/durable` with
`GET /api/sessions/{id}/journal` and `console/repo`, closing the direct-`@db` debt;
**wave 3** makes production `console/core` filesystem-free and moves retention, the usage-ledger
read, MCP catalog writes and secret read/health into `console/durable` behind core ports;
**wave 4** adds the schema-v7 outbox and MCP-catalog reconciler (Phase 4 first slice); **wave 5
(Phase 2a, 2026-12-28)** moves the console secret store and tool artifact store to
`console/durable`; **wave 6 (Phase 4b, 2026-12-28)** adds the second outbox projection (tool active
directories) and DB-first revoke, schema stays v7.

### Wave 1 — Phase 1

- **Console continuation uses the host's durable briefing.** The socket launcher's
  `continue_session` (person-triggered only; K8s and legacy local refuse continuation) passes
  `--resume <message>` via `SessionSpec.resume`; the host builds the factual recovery briefing
  and includes the new task. `--resume <task>` on a legacy session with no journal still runs the
  new task and states that no journal exists; a bare `--resume` with no task still errors.
  Started-without-finished operations stay **unknown**; no auto-resume/auto-retry/replay; no
  retry advice; `session.resumed` records the prompt as its task fact; a legacy no-journal
  run writes `session.started` with the new task.
- **Managed toolhost durable idempotency state.** `<home>/tools/state` (0700) is mounted
  read-write at `/state`; `LIMES_TOOLHOST_STATE=/state/idempotency.json`; the toolhost runs as
  the launcher user (root bootstrap hands the state dir/file to that user; rootless Podman gets
  `keep-id`; rootful Podman/Docker/Kiri omit it). A running container without the state
  bind/env/user is replaced rather than reused; lazy start and soft failure are unchanged. The
  state preserves started/finished facts only; there is still no auto-retry.
- **`console/core` off `console/db`.** Core owns `ProviderRecord`/`McpServerRecord` and
  `ActiveToolRecord`; DB loading/mapping lives in `console/server/mcp_registry.mbt`; the audit
  write is a `ConsoleAuditSink` port installed at composition (`console/server/audit.mbt`) and
  still appends the same `console_audit` rows (schema-v6 `detail` included), with tests using an
  in-memory/no-sink path. New `scripts/check-console-layers.sh` (in `just check`): only
  `console/db` imports `moonbit-community/sqlite3`/names `@db` in production; `console/core`
  imports neither; direct `@db` counts in `console/server`/`console/launcher` are printed and
  fail if they rise above the recorded baseline (Phase 3 debt).
- **Not implemented in wave 1 (partly closed in wave 2 and wave 4 below):** the console journal/
  checkpoint read model (`console/durable`, now read-only + API), moving the file store out of
  `console/launcher` (still pending), the server/launcher `@db` burn-down (now 0/0 via
  `console/repo`), the schema-v7 outbox and reconciler (first slice in wave 4 below; wave 6 adds the
  second projection; the rest of Phase 4 remains debt). Console continuation is
  person-triggered only; the host builds the briefing. `session.db`/`usage.db` and Postgres
  remain ADR 0032 Phase 2/3.
- **Verification:** host journal tests for `--resume <task>` and the no-journal legacy case; the
  socket launcher's continuation argv and K8s resume refusal; managed-toolhost create body
  (state bind, env, user, keep-id, reuse check); core blackbox tests with the audit sink port;
  the layer gate. Current totals: [verification](verification.md).

### Wave 2 — durable read model + repository layer

- **`console/durable` read model + `GET /api/sessions/{id}/journal` (Phase 2).** A read-only
  model over the host's `journal.jsonl`, `checkpoints/latest.json` and `memory/transcript.json`:
  tolerant parsing, SHA-256 chain verification (`verified`/`broken`/`absent`/`unreadable`),
  summary/unknown/waits/task counts, checkpoint state (`missing`/`invalid`/`stale`/`verified`,
  lagging = verified + `events_after_checkpoint`, ahead = `stale`), newest **200** events
  (summary/checkpoint over all), warnings. The route is GET-only (other verbs incl. `HEAD` →
  `405 Allow: GET`), auth 401 before 404/405, malformed/traversal id 400, unknown session 404
  equal to `/events`, launch-only record `200 available:false`, and returns exactly
  `{session, available, events, summary, checkpoint, warnings}`. It writes nothing, repairs
  nothing, records no audit row, returns no token, has no model route/prompt and no advice/
  recommendation wording; a stale checkpoint or unknown start is a fact. **MoonBit tests +15**
  (durable +13, server +2; 806 total at wave 2, 813 after wave 3). No browser UI; API only.
- **`console/repo` repository layer (Phase 3).** Domain records and persistence use cases for the
  control plane; `console/server` and `console/launcher` call `@repo`, so their production
  direct `@db` is **0/0** (was 131/28). `@db`/`limes/console/db` now appear only in `console/db`
  and `console/repo` (server/launcher keep `console/db` only in test-only manifest blocks);
  `repo.audit_sink()` backs core's audit port; row mapping is private to repo/db. The layer gate
  (`scripts/check-console-layers.sh`, 6 `ok` lines / 88 production files at wave 2; **7** /
  **92** after wave 3 below) holds the server/launcher ceilings at 0/0 and keeps core and durable
  off both. Behavior unchanged
  (audit actions/detail, read API, projects, file facts, skills rollback, tool proposals,
  MCP discovery, provider/MCP/active-tool loading, toolhost status).
- **Not implemented after wave 2 (wave 3 below closes core filesystem access; wave 4 adds the
  Phase 4 first slice):** file/blob-store
  extraction out of `console/launcher`
  (Phase 2); a journal UI; core's remaining filesystem reads/writes (closed in wave 3: retention,
  usage-ledger read, MCP catalog writes and secret read/health move behind core ports); the
  Postgres seam (Phase 3); the schema-v7 outbox and reconciler (first slice in wave 4 below, second
  projection in wave 6; the rest of Phase 4 remains debt); K8s toolhost
  lifecycle/skill delivery (parked). The target rule is durable-first, but a crash between a DB row and
  a derived file can leave the projection missing/stale until the next explicit boundary;
  today nothing auto-adopts/repairs/retries/resumes (the wave-4 outbox would retry only the
  idempotent host-owned MCP catalog write, never task/tool/LLM calls). `session.db`/`usage.db` and Postgres remain
  ADR 0032 Phase 2/3.
- **Verification:** durable read-model tests (hash vectors, chain, checkpoint states, bound,
  read-only, no policy words, traversal-safe ids) and route tests (405/401/400/404/200, no
  audit, no writes); existing server/launcher/db tests updated only where records moved;
  layer gate. Current totals: [verification](verification.md).

### Wave 3 — core filesystem closure

- **Production `console/core` is filesystem-free (Phase 3 remainder).** `@fs` appears only in
  core test files and `moonbitlang/x/fs` is a test-only import; core keeps policy, validation
  and records behind three composition-installed ports: `ConsoleAuditSink` (existing),
  `McpCatalogSink` (`write_catalog`/`write_session_catalog`/`list_session_ids`; install/clear)
  and `SecretReadPort` (`read`/`health`; install/clear), plus pure `secret_id_is_valid`.
  `quota.mbt` keeps only pure `sum_spend`/`sum_spend_text`; the retention module and the FS
  helpers (`lstat_kind`/`create_dir_all`/`remove_entry`) are gone from core.
- **`console/durable` owns the file adapters (no core import).** `retention.mbt` is the moved
  sweep (only `<home>/ephemeral/*`, never `sessions/`; `EPHEMERAL_DIR`, `DAY_SECONDS`,
  `RETENTION_INTERVAL_SECS`, `cutoff_for`, `candidates`, `prune`, `log_report`,
  `run_periodically`, `now_seconds`, `utf8_byte_compare`); `usage_ledger.mbt` is the file read
  (`read_usage_ledger`; missing = empty; Rust-style errors; invalid UTF-8 reported, not lossy);
  `mcp_catalog.mbt` writes `<home>/mcp/catalog.json` + `<home>/mcp/catalogs/<session>.json` and
  returns the raw candidate list (`mcp_catalog_sink()`); `secrets.mbt` is the read/health side
  (`secret_read_sync`/`secret_health`; read-only). At wave 3 only `console/launcher/secrets.mbt`
  wrote or deleted secret values (wave 5 moves write/delete to `console/durable`, below).
- **Composition and gates.** `console/server`'s `build_state` installs the audit sink, the
  durable MCP catalog sink and the durable secret read port (mapping durable fields onto the
  core ports; durable imports no core); its retention handlers use `@durable`,
  `enforce_spend_quota` composes `@durable.read_usage_ledger` + `@core.sum_spend_text`, and
  `mcp_registry`/`mcp_discovery`/`registries` keep calling core methods/`secret_*` through the
  installed ports; `console/src/main` uses `@durable.run_periodically`. The layer gate
  (`scripts/check-console-layers.sh`) adds core's no-`@fs` rule, now prints **7** `ok` lines and
  walks **92** production files / 8 manifests (server/launcher `@db` still **0/0**); the
  security gate allows durable writes only for `retention.mbt` and `mcp_catalog.mbt` and checks
  retention-only-ephemeral on the durable module.
- **Verification.** Durable tests: retention 6, usage ledger 3, MCP catalog 3, secret read/health
  2 (+14; durable 27 total); core −7 (6 retention + 2 quota-file tests moved, 1 FS secret test
  replaced by 2 port/validation tests; core 66 total); MoonBit 813 total. The rest of the
  durable read model (13) and the journal route tests (2 server) are unchanged.
- **Freehand.** Core keeps the policy/validation/records; durable owns only the file adapters
  and read model. Catalog writes and retention are explicit-boundary durable maintenance, not
  policy, advice, auto-repair or auto-retry; the secret read returns bytes only to the
  core/server lease/discovery path and is never logged, stored in DB or passed in argv; nothing
  writes the journal/checkpoint; `unknown` stays unknown.
- **Still not implemented:** the main file/blob store remains in `console/launcher` (Phase 2
  remainder; wave 5 moves the secret store and tool artifact store, leaving `files.mbt`,
  `human_files.mbt`, `artifact_manifest.mbt`, `git.mbt` and `skills.mbt`); no journal UI (API only); the wave-4 first slice below covers only derived MCP
  catalog projections — the rest of Phase 4 (outbox rows for other cross-store writes, outbox
  pruning/retention, a person UI and a background/automatic reconciler) remains debt, and a crash between DB and a
  derived non-catalog file can still leave it missing/stale until the next explicit boundary
  (nothing auto-adopts/repairs/retries/resumes); the
  Postgres seam and target repository/runtime/durable ports for the remaining file/store operations
  remain Phase 3; `session.db`/`usage.db` remain ADR 0032 Phase 2; K8s toolhost
  lifecycle/skill delivery stay parked.

### Wave 4 — Phase 4 first vertical slice: schema v7 outbox and MCP-catalog reconciler

**2026-12-27.** [ADR 0037](adr/0037-durable-and-sqlite-layers.md), [mcp.md](mcp.md#derived-projections-outbox-and-reconciler-adr-0037-phase-4a4b),
[operations](operations.md#console-state-store-sqlite-wal), [verification](verification.md). This is
the **first vertical slice of Phase 4**, not the whole phase: at wave 4 only derived MCP catalog projections
are outbox-backed (the wave-6 section below adds the second projection, tool active dirs, and DB-first
revoke); other cross-store writes, outbox pruning, a UI and a background/automatic
reconciler remain debt.

- **Schema v7 + same-transaction enqueue.** A new `outbox` table (`id`, `created_at`, `fact_kind`,
  `fact_id`, `action`, `target`, `attempts`, `status` ∈ `pending`/`done`/`failed`, bounded
  `last_error`, fixed `detail_json`) with `outbox_status_id(status, id)`; migration v6→v7 only
  creates the table/index and preserves rows/triggers; a fresh DB ends at v7; v1–v6 migrate; an
  older console refuses v7. One `refresh_mcp_catalogs` row (`target="mcp/catalogs"`) is enqueued
  in the **same SQLite transaction** as each of six facts: `upsert_mcp_server`, `delete_mcp_server`
  (only when a row was actually deleted), `set_mcp_server_allowlist`, `activate_tool`, `revoke_tool`
  and `save_toolhost`. Upserts, allowlist re-sets and toolhost saves enqueue **conservatively**
  even when the stored values are unchanged (materialization is idempotent, and deleted-catalog
  repair relies on the row); a missing delete or a rolled-back DB transaction enqueues nothing; a
  failed outbox insert rolls the fact back. Server-level compensation around a failed request can
  leave a pending refresh row from an intermediate write when the net stored state is unchanged
  (harmless and idempotent). `refresh_mcp_catalogs` with target `mcp/catalogs` is the only action
  the console currently produces; arbitrary/unknown action rows exist only as manually seeded DB
  rows/tests. `detail_json` is `{"reason":"<mutation>"}`; rows never carry secrets, credentials,
  values, argv, host paths or user content beyond the fact id in its own column.
- **Outbox facts and explicit boundary.** `pending` = enqueued, not yet attempted; `done`; `failed`
  (last attempt failed); `open` = pending+failed. Every done/failed mark increments `attempts`;
  `done` clears `last_error`; `failed` stores bounded factual text (≤1000 **code units**; may name
  the failed catalog path, never a secret/credential/value/argv). Rows are **never deleted/pruned**
  in this slice (no outbox retention yet). `refresh_mcp_registry` materializes the global and
  per-session catalogs when the effective signature changed **or** an open `refresh_mcp_catalogs`
  row exists, so an enqueued change always forces an actual idempotent write (and repairs a
  deleted/stale catalog with an unchanged signature). Only after a successful materialization does
  `state.mcp_signature` advance and do open action rows become done; a failed write warns and marks
  open action rows failed with the factual error. The global and per-session catalog writes are
  both attempted and their errors joined, so a partial failure can leave one new catalog file:
  catalogs are non-authoritative, the signature stays old and the rows stay failed, and the next
  explicit boundary or person reconcile repairs them (no atomic rollback across catalog files is
  claimed). A failed open-row count conservatively materializes; DB mark failures warn only. With
  unchanged signature and zero open rows there is no file I/O and no marking. `state.mcp` still
  reflects the newly loaded effective control.
- **API + reconciler (person-token only).** `GET,HEAD /api/outbox` returns facts newest-first:
  `status` default `open` (`open|pending|failed|done|all`), `limit` default 50/max 200 (400
  invalid), body `{summary:{pending,failed,done}, status, limit, rows:[{id,created_at,fact_kind,
  fact_id,action,target,attempts,status,last_error,detail}]}`; `summary` always covers every status
  and `detail` is parsed tolerantly (`{}` on empty/malformed). `POST /api/outbox/reconcile` is
  strictly person-triggered: bounded open batch (`limit` default 20/max 100, 400 invalid) oldest
  first (`id ASC`), grouped by **action** (the handler key; `target`/`fact_kind` are not part of it
  today); `refresh_mcp_catalogs` materializes the catalogs once per batch; rows are marked
  done/failed; unknown actions fail with the factual `no reconciler handler for outbox action
  "<action>"` and remain failed for later passes; response is `200` facts `{processed, done, failed,
  summary, results:[...]}` even when rows failed. Only **outbox-table** read/mark (and
  summary/list) errors are `500` — an effective-control/registry load failure, catalog write
  failure or unknown action is recorded as a failed fact with `200`. It is idempotent for the
  produced action (a clean second pass returns `processed:0`); there is no head-of-line guarantee
  for manually seeded unknown action rows. No audit row (25 actions unchanged), no model
  route/prompt, no secrets; the reconciler changes no DB facts (MCP rows, allowlists, tools,
  grants, toolhost rows, secrets, sessions), enablement, policy or launches and retries no
  task/tool/LLM/session call. Both routes use exact-path routing, `Allow`, auth-before-404/405 and
  the existing bearer token. There is no background loop, automatic reconciler or UI panel: startup
  runs the existing explicit-boundary refresh, which materializes the catalogs and may resolve open
  refresh rows (a failed write marks them failed; a later startup with the blocker gone marks them
  done — the restart test pins attempts 1→2), afterwards prints a warning only when pending+failed
  > 0, and never calls `POST /api/outbox/reconcile`. A fresh home records one `toolhost` row at
  startup (`save_toolhost`), which startup refresh marks done — the baseline is one `done` row.
- **Freehand.** Outbox/reconciler is host-owned storage maintenance only: `pending`/`failed`/`done`,
  `attempts` and bounded `last_error` are facts; no advice, ranking, auto-resolution or retry
  classification; the startup warning is factual. No outbox row or `last_error` is exposed through
  a model route, prompt, tool, capability or catalog; the outbox API is person-token only and adds
  no new mount. Locally the agent gets `<home>` read-only at `/state`; `console.db` is `0600` on
  that bind, so its readability follows the existing uid/permissions and mount boundary (ADR 0032),
  not an outbox-specific gate. `last_error` is bounded factual text (≤1000 code units) with no
  secret/credential/value/argv, may name the failed catalog path, and is visible only to the
  person-token API/console log. The reconciler writes only the derived MCP catalogs (never
  authority; the gateway lease/policy stays authoritative), never changes facts/grants/
  enablement/policy/sessions/toolhost state/launches, never reads the journal/checkpoint, and
  never auto-adopts/repairs/resumes/retries a task, tool call, LLM request or session. Startup may
  run the existing explicit-boundary catalog refresh and resolve open refresh rows; there is no
  background loop or automatic reconciler.
- **Verification.** MoonBit **831** (console **542** = src 98, server **95**, core 66, launcher
  156, session 41, db **57**, repo **2**, durable 27; wasm 116 / js 111 / native 604); shell
  checks **1931** unchanged; layer gate 7 `ok` lines / **95** production files / 8 manifests
  (new `console/db/outbox.mbt`, `console/repo/outbox.mbt`, `console/server/outbox.mbt`); 37 ADRs;
  25 audit actions; 20 interfaces; 43 golden cases. Wave-4 tests: db +9 (`outbox_wbtest.mbt`:
  fresh v7, v6→v7 migration, six enqueue sites, rollback both ways, filters/counts/mark/limits),
  repo +2 (`outbox_wbtest.mbt`: constants/mapping/filtering/counts and mark-by-id), server +7
  (`outbox_wbtest.mbt`: routes/Allow/auth, GET validation/facts, explicit boundary + deleted-
  catalog repair, failed-write fact then reconcile repair, bounded/idempotent/reconcile-unchanged-
  facts, detail parsing and unknown-action message, and a restart test showing the startup
  explicit boundary resolves a failed refresh row once the blocker is gone). `console/repo` now
  has its own tests; the old "repo has no tests of its own" claim no longer holds.
- **Still pending, stated honestly (wave-4 state; wave 5 moves two stores and wave 6 adds the
  tool active-dir projection + DB-first revoke):** the rest of Phase 4 — outbox rows for the other cross-store
  writes (file seeds/uploads/workspaces/snapshot blobs, human files, Git seeds, skills
  staging/index, tool artifact/candidate/active directories), outbox pruning/retention, a person
  UI for outbox/reconciler, and a background/automatic reconciler (none today; startup/explicit
  boundaries may materialize idempotent catalogs). Pre-existing cross-store rollback gaps outside
  the catalog projection (e.g. tool revoke removes the active directory before the DB revoke —
  replaced by DB-first + visible repair in wave 6; toolhost start/stop acts before persisting the
  row) remained/remain. The main file/blob store still lives in `console/launcher` (Phase 2
  remainder; wave 5 moves the
  secret store and tool artifact store, leaving the rest); target
  repository/runtime/durable ports for the remaining file/store operations and the Postgres seam
  (Phase 3); a journal/checkpoint UI (API only); `session.db`/`usage.db` (ADR 0032 Phase 2) and
  Postgres (ADR 0032 Phase 3); K8s toolhost lifecycle/skill delivery (parked). At wave 4 only MCP catalog
  projections were outbox-backed; wave 6 adds the tool active-dir projection, while other cross-store
  projections still have no outbox row.

### Wave 5 — Phase 2a: console secret store + tool artifact store move to durable

**2026-12-28.** [ADR 0037](adr/0037-durable-and-sqlite-layers.md),
[operations](operations.md#console-state-store-sqlite-wal),
[mcp.md](mcp.md#model-proposed-tools-adr-0033-phase-1), [limitations](limitations.md),
[verification](verification.md). Phase 2a is the first file-store slice of Phase 2, not the whole
phase: the remaining main file store and toolhost lifecycle stay in `console/launcher`, and at
wave 5 tool active dirs are not outbox-backed (the wave-6 section below adds `sync_tool_active`).

- **Secret store — `console/durable/secrets.mbt` is the sole value owner.** Existing sync
  `secret_health`/`secret_read_sync` (mapped onto core's `SecretReadPort` by the server) plus
  moved `secret_id_prefix`/`secret_id_length`/`is_secret_id`/`secret_write`/`secret_delete`;
  async calls use `@afs` (`moonbitlang/core/async/fs`), sync read/health stays on `x/fs`. Same
  behavior/error sentences: exact bytes (no trailing newline), private `.tmp` `0600` + chmod +
  atomic rename replace with cleanup on failure, directory `0700` (created/tightened;
  symlink/non-directory refused), invalid ids refused before any path is formed, delete
  idempotent and unlinking a symlink without following it; no secret value appears in an error
  sentence, log, DB, audit or catalog, and the stable missing/invalid-id/symlink/non-regular/
  no-dir errors (and idempotent missing delete, which returns `Ok`) omit the secret-file path —
  some underlying `x/fs` errors on read/write/chmod/rename/delete may include the operation
  path, and secret-directory setup errors quote `<secrets_dir>`.
  `console/launcher/secrets.mbt` + tests deleted; launcher's unused async `secret_read` dropped;
  server `registries.mbt` calls `@durable.is_secret_id`/`secret_write`/`secret_delete`; core
  `SecretReadPort`/pure `secret_id_is_valid` unchanged. No core/repo/DB import, no spawn.
- **Freehand (secret store).** Durable is the only production secret-value reader/writer. Writes
  happen only from the person-authenticated registry API; reads only via core's `SecretReadPort`
  for gateway leases and person-triggered MCP discovery. Values never enter `console.db`, audit,
  logs, argv, catalogs or errors; no new route/tool/model capability; the local `<home>`
  read-only `/state` `console.db` caveat is unchanged.
- **Tool artifact store — `console/durable/tools.mbt`.** `console/launcher/tools.mbt` + its 6
  tests moved/adapted to `console/durable/tools.mbt` (~1,286 lines with private launcher helper
  copies) and `console/durable/tools_wbtest.mbt` (~726 lines); public API/type/constant names
  preserved (`ToolManifest`, `ToolProposalArtifact`, prefixes, validation, candidate/active
  helpers, `tools_active_nonempty`, `read_tool_proposal`, `store_tool_candidate`,
  `remove_tool_candidate`, `materialize_active_tool`, `remove_active_tool`). Behavior, error
  text, `0755`/`0644` modes, layout and `.tmp`/`.old` atomic replacement unchanged; async fs uses
  `@afs`; hidden staging excluded from `tools_active_nonempty`. Server `tool_control.mbt` calls
  `@durable` for moved symbols (keeps `@launcher.now_seconds`/`random_id`/`sha256_hex`);
  `mcp_registry.mbt` calls `@durable.tools_active_nonempty`; launcher `toolhost_wbtest.mbt`
  imports durable test-only. Durable production imports no core/repo/DB and spawns nothing
  (`async/process` test-only for `stat -c %a` mode checks). Tool manifest validation now lives
  with the durable store rather than core (target-placement debt); at wave 5 active dirs remain
  explicit-boundary, **not outbox-backed** (wave 6 below adds `sync_tool_active`); the toolhost stays runtime and reads `active/`
  read-only.
- **Freehand (tool artifacts).** Candidates/active are host-owned derived files written only at
  explicit validated boundaries (proposal store, auto/person activation, revoke); the model
  cannot write the store (only its ephemeral work copy and the proposal/control route); the
  toolhost reads `active/` only; no auto-capture/auto-grant/auto-activation change; validation/
  digest/size/symlink checks are environment facts; capability policy/grants stay in server/core;
  no new model route/prompt/capability; no spawn in production durable.
- **Gates and counts.** `scripts/check-console-security.sh` scans `@fs.` and `@afs.` writes and
  allows durable writes only in `console/durable/{retention,mcp_catalog,secrets,tools}.mbt`
  (beyond launcher/session/src/db); its key/comment text records the durable secret store as the
  only value reader/writer. Production walk **94** (was 95: launcher lost two files; durable
  gained only `tools.mbt` because `secrets.mbt` already existed — net −1); layer gate still 7
  `ok` lines, 94 files / 8 manifests, server/launcher `@db` 0/0, core filesystem-free.
  `console/durable/moon.pkg` aliases `async/fs` as `@afs`, adds `x/crypto` and test-only
  `async/process`; `console/launcher/moon.pkg` imports durable test-only. MoonBit **831**
  at wave 5, then **833** after the Windows-safe test port adds 2 launcher skill-symlink tests
  (wasm 116 / js 111 / native 606; console **544** = src 98, server **95**, core 66,
  launcher **148** (was 156), session 41, db **57**, repo **2**, durable **37** (was 27); gateway
  54; forge 8); shell **1931**; 37 ADRs; 25 audit actions; 20 interfaces; 43 golden. Wave 5 moves
  **10 tests** with no net total: launcher −10 (tools −6, secrets −4), durable +10 (tools +6,
  secret write/delete +4; durable secrets total 6 incl. 2 read/health). `durable 37 + launcher
  146 + server 95 = 278` passed.
- **Still pending, stated honestly (wave-5 state; wave 6 below adds the tool active-dir outbox
  projection):** the **remaining main file/blob store stays in
  `console/launcher`** — `files.mbt` (uploads, sources, workspaces, snapshots, declared
  `outputs/artifacts.json` manifest), `human_files.mbt`, `git.mbt` (repo seeds/clone/push/
  projects), `skills.mbt` (Git clone + skill bytes/enable/disable/delete), plus runtime and
  toolhost lifecycle; Phase 2 is not complete and the launcher is not yet runtime-only. Tool
  manifest validation moved to durable instead of core (core policy/validation target debt); at
  wave 5 tool active dirs have no outbox rows (wave 6 adds them); the rest of Phase 3's repository/runtime ports and the
  Postgres seam, the rest of Phase 4 (other cross-store projections, outbox pruning, UI,
  background/automatic reconciler retry), a journal UI, `session.db`/`usage.db`, and K8s toolhost
  lifecycle/skill delivery remain open.

### Wave 6 — Phase 4b: tool active-directory outbox projection, DB-first revoke, startup sync

**2026-12-28.** [ADR 0037](adr/0037-durable-and-sqlite-layers.md#update--2026-12-28-wave-6-phase-4b--tool-active-directory-outbox-projection-db-first-revoke-startup-sync),
[mcp.md](mcp.md#derived-projections-outbox-and-reconciler-adr-0037-phase-4a4b),
[operations](operations.md#console-state-store-sqlite-wal), [limitations](limitations.md),
[verification](verification.md). Phase 4b adds the **second derived projection** to the transactional
outbox — the tool active directories — and moves tool revoke to **DB-first**. Schema stays **v7**;
no table, column, index, migration, API shape, route, audit action, interface or package changes.

- **Two outbox actions; double same-transaction enqueue.** `refresh_mcp_catalogs` → `mcp/catalogs`
  (wave 4) and `sync_tool_active` → `tools/active` (new; `outbox_action_sync_tool_active`/
  `outbox_target_tool_active` exported by `console/db` and `console/repo`). `activate_tool` and
  `revoke_tool` enqueue **two rows each in one transaction**: `refresh_mcp_catalogs` first (lower
  id), then `sync_tool_active`, same `created_at`/reason (`activate_tool`/`revoke_tool`), fact kind
  `tool`, fact id = tool id. The other four mutations (`upsert_mcp_server`, `delete_mcp_server`,
  `set_mcp_server_allowlist`, `save_toolhost`) still enqueue one refresh row. Failure of either
  insert rolls the tool/grant/revocation and both rows back; missing/failed/rolled-back mutations
  enqueue nothing; conservative semantics for upserts/allowlist re-sets/toolhost saves unchanged.
  `sync_tool_active` rows carry no secret/credential/argv; bounded `last_error` may name the failed
  catalog/active/candidate path. Compatibility: an older wave-5 v7 console treats `sync_tool_active`
  as an unknown action failed fact and does not maintain active dirs (no data loss; keep the
  pre-upgrade backup).
- **Durable tool store (`console/durable/tools.mbt`).** `read_tool_candidate_artifact(home, tool_id)`
  validates and returns a candidate artifact (id `tl_`+24 hex; lstat chain with no symlink following;
  candidates root/candidate dir real dirs; manifest regular ≤ cap, valid UTF-8, parsed; entry regular
  non-empty ≤ cap; wasm SHA-256 must match the manifest; writes nothing). Operator grant now reads
  candidates through it; the server's direct candidate `@fs` reader is removed. `sync_active_tools(home, specs)`
  is a full idempotent sync of `<home>/tools/active/`: validate names and duplicate name/id up front
  (tool-id format is checked when the candidate is read; duplicate name/id refused before any FS change); remove every entry not in the desired set first (revoked/
  stale/orphan files and hidden `.tmp-*`/`.old-*`, unlinking symlinks never followed); materialize
  each desired tool from its candidate via the existing atomic `0755`/`0644` materializer, requiring
  the candidate manifest `name` to equal the desired active name (mismatch is a per-tool error with
  last-good preserved and others proceeding); per-tool
  failures are joined (`could not materialize active tool "name": ...`), other tools proceed, and an
  existing last-good active dir for a failed tool is preserved; empty specs create no `tools/`/
  `active` when absent (or empty an existing active root); symlinked/non-directory roots are
  refused; no DB/toolhost/policy/candidate deletion.
- **Server explicit boundaries and concurrency (`mcp_registry.mbt`, `tool_control.mbt`, `outbox.mbt`).** Shared
  `load_active_tool_specs` (via `@repo.list_active_tools`) + `sync_tool_active_dirs` (durable) +
  `refresh_tool_active_dirs` (sync, then mark all open `sync_tool_active` rows done; on error warn
  and mark failed; mark failures warn only), plus the package-level **process-local** `@async.Mutex`
  `tool_active_lock`. Person grant reads the candidate through durable
  (tampered/missing candidate → 500 before DB/active-dir/events), pre-materializes before DB
  (failure → 500, DB pending unchanged; **DB failure rolls back through a DB-derived active-dir
  refresh — pending orphan removed, other active tools preserved, no blind remove-by-name — and
  returns 500**), then after the committed DB activation runs `refresh_tool_active_dirs` (warn/
  failed fact, never 500) before ensure-toolhost/events/catalog refresh. Auto activation
  (`propose_and_activate`) has the same pre-materialize/rollback behavior and post-commit sync.
  Grant, auto activation and revoke run in locked critical sections that acquire `tool_active_lock`
  **before** the pending/live status check and hold it across candidate read/pre-materialize, the DB
  commit and the active-dir sync + marks: a concurrent second grant observes the committed state
  (one 200, one 409), a stale DB snapshot cannot re-materialize a revoked tool or mark newer rows
  done. **Revoke is DB-first:** `repo.revoke_tool` commits first (2 rows), then
  `refresh_tool_active_dirs` removes the active dir and repairs
  stale/orphans; DB failure leaves the active dir untouched and returns 500; a committed revoke with
  sync failure returns 200 with the DB revoked, the sync row failed, the catalog removes the tool
  when its refresh succeeds, and retry/startup repairs. The old pre-DB `remove_active_tool` is gone. This closes the old
  "remove active dir before DB revoke" gap by making the DB win; a stale active dir from a failed
  removal remains visible as a failed fact and could still be served by a hot-reloading toolhost
  until a boundary/reconcile succeeds (residual risk).
- **Startup order; reconciler; warning.** `initialize_registries` runs `refresh_tool_active_dirs`
  (self-locking) **before** the existing lazy toolhost start/refresh check (repairs missing/stale DB-active dirs
  and removes orphans/hidden entries first; marks open sync rows done/failed; never starts/stops a
  toolhost or calls reconcile), then the existing managed-toolhost lazy rule (if active dirs remain
  nonempty on the socket backend it may start the managed toolhost; sync itself no container action;
  external override/Noop unaffected; **a failed startup sync does not block the lazy rule**),
  provider reload, `refresh_mcp_registry` (catalog explicit
  boundary, resolves refresh rows) and the startup report. Fresh-home baseline unchanged: no
  `tools/`/`tools/active`, one done `toolhost` row. `POST /api/outbox/reconcile` handles both actions
  at most once per batch in first-appearance action order (rows within a group are id order): `sync_tool_active` loads DB active tools →
  durable sync → marks only that group's ids, with the load+sync+mark sequence under
  `tool_active_lock`; load/sync failures are failed facts with 200; only
  outbox-table read/mark/summary errors are 500; no DB facts/grants/toolhost/session/audit/journal
  changes, no toolhost start/stop; person-triggered only, no background loop. `GET,HEAD /api/outbox`
  shape unchanged (actions/targets values now two kinds); rows never pruned; no outbox UI. Warning
  text: `N derived-projection outbox row(s) need reconciliation (pending P, failed F); POST
  /api/outbox/reconcile retries host-owned projection writes (MCP catalogs, tool active dirs)`;
  startup explicit boundaries may resolve rows before the warning.
- **Freehand.** DB active tool rows decide the desired active set; candidates are authority for
  artifact bytes and the candidate manifest `name` must equal the desired active name (mismatch is a
  per-tool error, last-good preserved); active dirs are derived/non-authoritative and now outbox-backed; last-good active
  dirs are preserved on per-tool failure; candidate missing/invalid → failed fact (may name
  candidate/active path; no secret); model still cannot write the store; no new model route/prompt/
  tool/capability; toolhost reads `active/` read-only; no auto-enable/grant/capture; no auto-adopt/
  resume/replay; person triggers reconcile or the next explicit boundary; startup never calls the
  reconcile API or runs a background loop. Active-dir mutations/syncs serialize on the process-local
  `tool_active_lock` (one console process per home; no cross-process lock); a failed activation
  rolls back from the DB active set (not blind remove-by-name).
- **Verification.** Wave 6 adds **16** tests: `console/db` +1 (57→58; tool activate/revoke
  enqueue catalog and tool-active rows with the operation timestamp, and a failing second enqueue
  rolls tool/grant/revocation + first row back), `console/repo` +1 (2→3; tool two-row enqueue and
  per-action mark isolation), `console/durable` +5 (37→42; candidate read/corruption, symlink
  refusals, sync materialize/remove/idempotence, spec/last-good failure, candidate-manifest-name
  mismatch; tools tests 6→11), `console/server` +9 (95→104; outbox 7→13 — activation/revoke both
  rows done, forced sync failure→reconcile repair, startup resolves failed sync row, startup
  orphan removal + baseline, startup recreates missing active dir, both actions in one batch;
  tool_control 6→9 — operator grant reads/verifies the candidate through durable, concurrent
  double grant serializes to one 200/one 409 with consistent dir+rows, failed grant rolls back
  through DB-derived sync repairing another active tool and removing the pending orphan).
  Console **560** = src 98, server **104**,
  core 66, launcher **148**, session 41, db **58**, repo **3**, durable **42**; native **622**;
  MoonBit total **849**; shell **1931**/Node **151** unchanged; production files **94**; layer
  gate 7 `ok`/94/8; security gate 6 ok/94; 37 ADRs; 25 audit actions; 20 interfaces; 43 golden.
- **Still pending, stated honestly:** other cross-store projections still have no outbox row
  (uploads/sources/workspaces/snapshot blobs, human files, Git seeds, skills bytes/enable state)
  and the remaining main file store stays in `console/launcher` (Phase 2 not complete); tool
  manifest validation sits in durable rather than core; the pre-existing toolhost
  start/stop-before-row gap remains; a persistently failing revoked active-dir removal is a
  stale-dir residual risk (may be served by a hot-reloading toolhost until a boundary/reconcile
  succeeds; if removal keeps failing, startup sync also fails and the lazy rule may still see the stale dir);
  last-good active bytes can still be served while a candidate read fails; `lstat` non-not-found
  errors are treated as `Unknown`/absent (EACCES/EIO edge; a sync could mark done with inaccessible
  remnants); a failed startup sync does not block the lazy rule; candidate read is lstat-then-read
  (TOCTOU); the toolhost scans hidden/symlinked entries (pre-existing); the lock is process-local
  only (no cross-process lock); outbox rows are never pruned, no outbox UI, no background/automatic reconciler, no
  journal UI, `session.db`/`usage.db`, Postgres seam or K8s toolhost lifecycle/skill delivery yet.

### Agent bash basics closure (2026-12-28)

**What closed.** The prompt (`kernel/src/prompt.mbt`) now states the contract factually —
capabilities, defaults, bounds, paths and wire shapes, not workflow advice (Freehand check:
[architecture — Agent shell contract](architecture.md#agent-shell-contract)) — and the host
(`crates/host/src/agent_host.rs`, `crates/host/src/tasks.rs`, `crates/host/src/bwrap.rs`,
`kernel/src/protocol.mbt`, `kernel/loop/loop.mbt`) matches it: each `exec` is a fresh `bash -lc`
in the task workdir (`$PWD`, and `$LIMES_WORKDIR` on the local runtime; `cd` and environment
exports do not persist), stdin is `/dev/null` (plain/batch previously inherited the host's
stdin), `timeout_s` defaults to 120 when unset (clamped to 1–86400; a default, not a fixed
policy), combined stdout+stderr is capped at 1 MiB with a
`[output truncated at N bytes]` marker then `[exit N]`. A plain or batch command that hits its
deadline keeps the output printed before it plus `[killed after Ns timeout]` and exit 124,
matching `execute-until` and OpenSandbox; markers are appended without doubling a trailing
newline or adding a leading newline on empty output (`before` → `before\n[marker]`, `before\n` →
`before\n[marker]`, empty → `[marker]`), so a timed-out task log is `before-task-timeout` then
`[killed after 1s timeout]` on the next line with no blank line (`wc -l` = 1). A local shell or
agent task's `workdir` must stay
inside the task workdir (relative, or absolute within it; created if missing; `..`, root/prefix
and symlink components refused; agent tasks resolve it synchronously before recording, so a
rejected task leaves no meta/ledger row, task directory, log or file); a local shell task runs
there, while a remote shell task's `workdir` is a POSIX absolute sandbox path: trimmed, blank
means absent, and anything not starting with `/` (relative or Windows-style `C:\work`) is
refused as `a remote shell task's workdir must be an absolute path in the sandbox`; it is
passed to the provider as `cwd` (OpenSandbox's `command_body` pins the override) with no local
containment/creation. `spawn`/`wait`/`all` show a local shell task's log path as
`$LIMES_SESSION_DIR/log/tasks/<id>.out` (the prompt says a local log is readable with a normal
command; a remote provider's path may be a URL; absolute paths and URLs stay as given), and
`task all` prints a finished shell task's line once, a finished agent task as `#1 finished:
<summary> at $LIMES_SESSION_DIR/agents/agent-1`, and running/cancelled tasks with
`$LIMES_SESSION_DIR/log/tasks/1.out`; an all-background batch lists both tasks with their log
paths. A single `exec` with `"background":true`
is shorthand for a plain shell task; `stop_on`, `hang_s` or `stream` together with it is
rejected as `bad-background: background work is a plain shell task: stop_on, hang_s and stream
apply only to a single foreground exec` rather than silently dropped, and the command does not
run. The prompt states the batch all-or-nothing background rule factually (put `background` on
every command; mixing is rejected) and qualifies the process-namespace claim with "When the
host allows it", matching the host's probe-and-degrade behaviour.

**P0/P1 containment follow-up.** A model-chosen shell-task `workdir` could previously escape
the session workdir (`..` or an absolute path), letting `bwrap` bind the session root (with
`meta.json`/`exec.jsonl`) or an arbitrary host directory read-write; `resolve_task_workdir` now
constrains both shell and agent task workdirs inside the session workdir and validates before
creation/recording. `BwrapPlan::build` also refuses a workdir equal to/inside the session
directory or a symlinked workdir/session directory. The "session root unmounted" guarantee assumes
the session directory is outside the bound workdir (the deployment's separate `/state` and
`/work`). `command_env` now sets `LIMES_WORKDIR` to
the command's actual absolute workdir for local plain exec, shell tasks with a `workdir`, and
agent children, so it matches `$PWD`; a remote provider may keep its own environment values (only
`$LIMES_TRANSCRIPT` is injected).

**Residual-closure follow-up.** Silent field drops are now typed rejections: exec/batch
`workdir`/`env` → `bad-workdir`/`bad-env` (batch reasons name the command); batch-level or
per-command `stop_on`/`hang_s`/`stream` → `bad-batch-watch`; top-level batch `background` →
`bad-batch-background: a batch has no top-level background: background belongs on each command`
(per-command `background` still works); a batch mixing background and
foreground commands → `bad-batch-mix: a batch is either all background or all foreground; mixed
batches are rejected` (homogeneous all-background and all-foreground batches are accepted);
task/job/subagent `background` → `bad-background`, stop fields → `bad-task-watch`, `env` →
`bad-env`; a non-spawn task op (`poll`/`wait`/`cancel`/`all`) with non-null `workdir` →
`bad-workdir: workdir belongs on a task spawn, not on op <op>`; `done` rejects known extras
(`bad-workdir: done has no workdir field`, `bad-env: done has no env field`, `bad-background:
done has no background field`, `bad-watch: done has no output watcher; stop_on,
hang_s and stream belong on an exec`); a non-boolean `background` and non-string task `workdir`
→ `bad-background`/`bad-workdir`. Watch fields (`stop_on`/`hang_s`/`stream`) on
batch/task/background/done are refused by presence, including `null`/`false`/empty, while
`background:null`/`workdir:null` still count as absent and a single exec's null stop fields keep
their typed rejections (`bad-stop-on`/`bad-hang`/`bad-stream`); `background:false`/`null` stays
a foreground exec; a rejected reply runs no command. Markers are appended without doubling a
trailing newline or adding a leading newline on empty output, the same rule for plain/batch/
watch, human and pattern stops and task logs, so a timed-out task log has no blank line before
`[killed after 1s timeout]` (`wc -l` = 1; the Rust timeout test asserts the exact output). A
**local** background shell task that hits
its own `timeout_s` still ends `Cancelled` on the WIT wire (WIT has no timeout state), but the
timeout is a durable host fact in three layers: its log ends with `[killed after Ns timeout]`
after the partial output, the **task ledger** `log/tasks/index.jsonl` end event gets
`"timed_out": true` when its own deadline fired (absent for an explicit cancel/person stop;
replayed from the ledger on resume), and the **session journal** `task.finished` gets
`"timed_out": true` when the terminal is observed (poll/wait/cancel/all; `status` stays
`cancelled`, detail empty; absent otherwise); `Tasks::timed_out(id)` feeds it. `task all` records
terminal `task.finished` facts for every terminal local or remote task it observes, through the
same `journaled_tasks` seen set as poll/wait/cancel (whichever call observes a terminal first
writes it; a remote task observed through `task all` records status but never `timed_out`). An
explicit cancel leaves no
marker and no `timed_out`; a remote provider's timeout state/log is provider-side (OpenSandbox
maps exit 124 to `Done` and the host appends no marker or `timed_out`; `timeout_s` clamped to
1–86400; the prompt states the local rule). The model still sees only its log marker and
`Cancelled` state, while the ledger/journal `timed_out` facts are host/person facts (the host
records the fact and makes no auto-retry/auto-cancel/stop decision). A remote shell task's `workdir` is trimmed and must
start with `/`: a relative or Windows-style `C:\work` path is refused with `a remote shell
task's workdir must be an absolute path in the sandbox`, blank is `None` (no local
containment/creation; OpenSandbox passes it as `cwd`). `task all` prints a finished shell task's
line once (`#1 exited with code 0; log $LIMES_SESSION_DIR/log/tasks/1.out`), a finished agent
task as `#1 finished: <summary> at $LIMES_SESSION_DIR/agents/agent-1`, and running/cancelled
tasks with `$LIMES_SESSION_DIR/log/tasks/1.out` (`#1 running at ...` / `#1 cancelled at ...`);
an all-background batch lists both tasks with their log paths. `task all` also records terminal
`task.finished` facts (with `"timed_out": true` for a local timeout) for every terminal local or
remote task it observes, through the same `journaled_tasks` seen set as poll/wait/cancel — a
listing-only model still leaves the outcome in the journal, and a remote task observed through
`task all` records status but never `timed_out`. Journal `task.requested` carries the
requested `workdir` as null or a string (the `jq` path is `.data.workdir`); the resolved actual
directory is recorded in a local shell task's `exec_log` and in an agent task's child command
facts only when the child runs commands; `task.started` has no `workdir`, and a remote shell
task's provider `cwd` is not recorded.

**Nested-bwrap follow-up.** The CLI convenience `LIMES_HOME=$work/.limes` used to expose the
session root through the workdir bind; `hidden_paths(workdir, session)` in `bwrap.rs` now hides
a nested home with a fresh tmpfs. When the home is strictly inside the workdir, the whole home
is hidden (`--tmpfs <home>` after the workdir bind) and only `memory/`, `log/tasks/`, `skills/`
and read-only catalogs are bound back inside; when the home is outside the workdir (deployment
`/state` vs `/work`) or the workdir is inside the home, nothing is hidden (the same-home case
is the follow-up below). `BwrapOptions.hide_paths` carries the paths; `Layout` tracks hidden
roots so binds/`--dir` inside the tmpfs are emitted correctly and the session root itself is
never bound. The bwrap unit test `a_session_inside_the_workdir_is_bound_after_the_workdir` was
extended (no new test function, so Rust stays 266) to pin the `hidden_paths` cases, the work
bind → home tmpfs → memory bind order and the absence of a session-root bind;
`tests/local_sandbox_tests.sh` adds six nested-`LIMES_HOME` assertions (nested CLI run and
summary, workdir cwd, hidden session records and home state, readable `$LIMES_TRANSCRIPT`
inside the hidden home, writable workdir), and `tests/host_tests.sh` adds one assertion that a
rejected task workdir starts no task and creates no agent session (`agents/` absent and no
`task.started`).

**Home==workdir private-state-hiding follow-up.** When `LIMES_HOME` *is* the workdir the
workdir itself cannot be hidden, so bwrap now hides every existing private host home tree with
a fresh tmpfs — `sessions/`, `human/`, `audit/`, `files/`, `uploads/`, `workspaces/`,
`ephemeral/`, `mcp/`, `tools/` — and replaces existing host home files `console.db`,
`console.db-wal`, `console.db-shm` and `host-bridge.json` with a read-only `/dev/null` bind
(`--ro-bind /dev/null <path>`); the model's own files in the workdir (e.g. `keep.txt`) stay
visible and writable. The current session's `memory/`, `log/tasks/` and `skills/` are bound
back inside the hidden `sessions/` tmpfs, and MCP catalog/skills read-only binds under hidden
trees still rebind. `hidden_paths` now returns multiple private dirs when `home == workdir`;
new `hidden_files`, `BwrapOptions.hide_files` and `Layout::hide_file` carry the file binds.
**Residuals:** hidden directories appear as empty mountpoints (contents hidden); root files not
in the known private list remain workdir content; and entries in the workdir named like those
private home trees or host home files are treated as host state and hidden, so a model file
with one of those names is hidden too — keep `LIMES_WORKDIR` separate from `LIMES_HOME` for a
clean model tree. Under the Freehand check the model's own workdir files remain, and host state
is hidden regardless. The bwrap unit test was extended with the `home == workdir` cases, the
`--ro-bind /dev/null` file bind and `keep.txt` not hidden; `tests/local_sandbox_tests.sh` adds
six same-home assertions (workdir=home run/summary/cwd, session records + private home trees +
`console.db` hidden, `$LIMES_TRANSCRIPT` readable, and the model's own `keep.txt` writable).

**Freehand alignment follow-up.** The prompt and wire errors were made factual — capabilities,
defaults, bounds, paths and wire shapes, not workflow advice — and the boundary is recorded as
the **Freehand check (agent shell contract)** in
[architecture](architecture.md#agent-shell-contract) (what stays with the model, what the
environment enforces, fact vs policy, what the model can see, deliberately not added). Prompt:
"A local shell task's workdir" (grammar), "Each exec is a fresh shell in the task workdir: cd
and environment exports do not persist to the next command", "a command changes directory or
environment with cd or inline assignments", "timeout_s sets its deadline", "A foreground
command belongs to the turn; a task outlives it"; "combine them in one line", "use the task
action…", "rather than polling" and "send two replies" are gone. Wire errors: `bad-batch-mix`
ends `mixed batches are rejected`, `bad-background` ends `apply only to a single foreground
exec` and `bad-batch-background` reads `a batch has no top-level background: background belongs
on each command`. `timeout_s` 120 is a default when the model did not choose, not a fixed
command policy. Markers are appended as facts without doubling a trailing newline or adding a
leading newline on empty output (`before` → `before\n[marker]`, `before\n` → `before\n[marker]`,
empty → `[marker]`) for plain/batch/watch, human and pattern stops and task logs; the Rust
timeout test asserts the exact `before\n[killed after 1s timeout]` output. `task all` now shows
a finished agent task with `$LIMES_SESSION_DIR/agents/agent-1`, a running task and a cancelled
task with `$LIMES_SESSION_DIR/log/tasks/1.out`, and an all-background batch starts both commands
as `[task N] at $LIMES_SESSION_DIR/...` with both logs and both `task all` entries. The prompt
test asserts the prompt contains no "send two replies", "combine them in one line" or "set
timeout_s to the time it deserves"; the host test checks the timed-out task log has `wc -l` = 1
with the marker last.

**Timeout-fact follow-up.** A local background shell task that hits its own `timeout_s` still
ends `Cancelled` on the WIT wire (no timeout state; the lifecycle is pinned), but the timeout is
now a durable host fact rather than only a log marker: (1) the log ends with
`[killed after Ns timeout]` (unchanged, no blank line); (2) the **task ledger**
`log/tasks/index.jsonl` end event gets `"timed_out": true` when the task's own deadline fired
(absent for an explicit cancel or person stop; replayed from the ledger on resume); (3) the
**session journal** `task.finished` gets `"timed_out": true` when the terminal is observed
(poll/wait/cancel/all), with `status` remaining `cancelled` and detail empty (absent otherwise);
`Tasks::timed_out(id)` feeds it. `task all` records terminal `task.finished` facts for every
terminal local or remote task it observes, through the same `journaled_tasks` seen set as
poll/wait/cancel (whichever call observes a terminal first writes it, so a listing-only model
still leaves the outcome in the journal; a remote task observed through `task all` records
status but never `timed_out`). Explicit cancel and person stop record no `timed_out`; a remote
provider's timeout stays provider-side (OpenSandbox maps exit 124 to `Done`; no host marker or
`timed_out`). The model still sees only the log marker and `Cancelled` state; the ledger/journal
`timed_out` facts are host-owned (person-readable, not model-visible through the shell). Under
the Freehand check the model acts on its log marker/state, the person can read the `timed_out`
fact, and the host records it without making an auto-retry, auto-cancel or stop decision.
`tests/host_tests.sh` adds two assertions: `a timed-out task records timed_out in journal and
task ledger` (`true|true`) and `an explicit cancel records no timed_out in journal or task
ledger` (`absent|absent`); the host timeout test now observes the deadline through `task all`
alone (`a job deadline cancels it on its own (observed through task all)`), asserting
`#1 cancelled at ...` and still passing the journal/ledger `timed_out` check.

**Agent-kernel Freehand alignment (memory/overflow) follow-up.** Context overflow no longer
trims or rewrites the transcript. On a provider `context-overflow`, the loop appends one factual
`[harness]` note — "the request was too large for this model; the oldest messages were omitted
from this request only. Your transcript file is unchanged and is yours to edit." — and sends
the NEXT request as a bounded view (system + the most recent 8 messages) via
`@protocol.trim`, used for that request only; the transcript keeps every message. If the
bounded view also overflows, the run exits 1 with `the model call failed: context-overflow`
rather than deleting memory: the transcript still keeps every message (including the early
output and the one `[harness]` note), the recovery request omits the oldest messages, and no
third request is made. There is no threshold compaction, automatic summariser or old-message
deletion; the model edits its own memory. `wire.trim`'s comment now says request view only. The
loop's stale advisory strings are aligned with the factual wire errors: a mixed batch is `a
batch is either all background or all foreground; mixed batches are rejected`, a malformed
batch is `malformed batch: commands must be a list of command objects`, and a shell task
naming a harness gets `a shell task has no harness field`. The protocol's unknown-action
message is corrected to `unknown-action: action must be exec, task or done, got: <x>`
(previously it listed `job` and `subagent` alongside the canonical actions); canonical actions
are `exec`, `task` and `done`, `job` and `subagent` remain accepted legacy aliases, and
`retry` is the rejection envelope.
`tests/llm_tests.sh` now runs five exec turns, a 400 overflow and done, checks the run exits 0
with summary `recovered without deleting memory`, and checks `context overflow keeps memory
and retries with a bounded request` = `yes|no|yes|yes|7` (`kept-early` kept in the transcript,
absent from the recovery request, the note in both, 7 requests); the old "recovered after
trimming"/"trimmed its memory and said so" labels are gone. A second-overflow scenario answers
`context-overflow` twice (full request, then bounded recovery request): the run exits 1 with
stderr `the model call failed: context-overflow`, the transcript keeps every message including
`kept-early` and one note, the recovery request lacks `kept-early`, and exactly 7 requests are
made (no third attempt); `a second context overflow fails the run with the typed error` =
`1|yes` and `a second overflow keeps memory and makes no third request` = `yes|yes|no|7`. The
LLM suite goes **21→23** (same 3 overflow checks plus the second-overflow scenario, new
labels) and shell goes **1977→1979**; no other count changes. Full model/environment split:
[Freehand check (agent loop)](architecture.md#freehand-check-agent-loop)
(the architecture also records the `context-overflow` line in the step-flow diagram and the
request-view table row).

**Residuals, stated honestly.** `work.execute` and batch commands still take no per-command
`workdir` or `env` (sending either is rejected), and batch/task stop fields are not supported
(rejected); a remote shell task's `workdir` is provider-defined and POSIX absolute-only, with no
local containment/creation, and the local containment check does not apply to the provider's
sandbox path (real OpenSandbox integration is deferred); remote `$LIMES_WORKDIR`/
`$LIMES_SESSION_DIR` may differ from the host's values; a nested `LIMES_HOME` is hidden with a
fresh tmpfs, and when `LIMES_HOME == workdir` the existing private home trees and
`console.db`/`console.db-wal`/`console.db-shm`/`host-bridge.json` are hidden while the model's
own workdir files stay visible; hidden dirs appear as empty mountpoints, root files outside
the known private list remain workdir content, and a model entry named like one of those
private trees/files is treated as host state and hidden too — keep `LIMES_WORKDIR` separate
from `LIMES_HOME` for a clean model tree; a **local** background shell task that reaches its
own `timeout_s` stays `Cancelled` on the wire while its log marker, task-ledger end event and
journal `task.finished` record the timeout (`timed_out: true`; absent for a cancel/person stop),
while a remote provider's
timeout state/log is provider-side (OpenSandbox maps exit 124 to `Done` and no host marker or
`timed_out` is appended); a remote `Task.at` is the provider's URL, not a readable path; output truncation
keeps head and tail for plain/batch commands and only the tail for streaming ones; there is no
PTY or interactive stdin; and `&` jobs are still not a lifecycle.
See [limitations](limitations.md#runtime-loop-and-sandbox).

**Verification.** Adds **1** kernel prompt test (`kernel/src/prompt_test.mbt`: `prompt: bash basics are
stated honestly`; kernel tests are wasm-only, so wasm 116→117, native stays 622; assertions
extended for the factual wording, the all-or-nothing batch background rule, remote shell
absolute workdir, the local-only timeout-marker/cancel distinction and the readable local log
path vs remote URL, plus absence of workflow advice — no "send two replies", "combine them in
one line" or "set timeout_s to the time it deserves"),
**1** Rust unit test (`plain_exec_deadline_timeout_keeps_partial_output`; 265→266; now asserting
the exact `before\n[killed after 1s timeout]` output), **31**
assertions in `tests/host_tests.sh` (234 `ok` lines: plain-exec stdin EOF; plain timeout partial
output + marker; shell-task workdir run + parent untouched; `$LIMES_WORKDIR` parity for plain
exec and a shell task; escaping shell/agent workdirs rejected with no side effects; a rejected
workdir starts no task and creates no agent session; unsupported
fields including a mixed batch and a non-spawn task `workdir` rejected with reasons and no
command run; batch stdin EOF; batch timeout partial output + marker/exit 124; timed-out task
log partial output + deadline marker with no blank line (`wc -l` = 1); an explicit cancel
leaving no timeout marker; a timed-out task recording `timed_out: true` in journal and task
ledger (`true|true`); an explicit cancel recording no `timed_out` in either (`absent|absent`);
the host timeout test observing the deadline through `task all` alone (`a job deadline cancels
it on its own (observed through task all)`), asserting `#1 cancelled at ...` and still passing
the journal/ledger `timed_out` check; journal
`task.requested` carrying the requested `workdir`; task log path display + model reads it;
`task all` log path once plus a finished agent task (`$LIMES_SESSION_DIR/agents/agent-1`), a
running task and a cancelled task; an all-background batch starting both commands as
`[task N] at $LIMES_SESSION_DIR/...` with both logs and both `task all` entries;
background+stop rejection + command not run) and **15** bwrap
assertions in `tests/local_sandbox_tests.sh` (63 `ok` lines with bwrap: task workdir runs in its
subdirectory; session root stays hidden; escaping workdir rejected without touching the session
root; six nested-`LIMES_HOME` assertions covering the nested CLI run/summary, workdir cwd,
hidden session records and home state, readable `$LIMES_TRANSCRIPT` inside the hidden home, and
a writable workdir; six same-home assertions for `LIMES_HOME == workdir` covering the
run/summary/cwd, hidden session records + private home trees + `console.db`, readable
`$LIMES_TRANSCRIPT`, and the model's own `keep.txt` writable), and 2 `tests/llm_tests.sh` checks (21→23: the second-overflow
typed-error and memory-kept/no-third-request checks); 1931→1979). The host stop test waits for `host.pid` before `limes stop` (load-robust).
The replaced protocol test covers strict rejections (including mixed batches, non-spawn
`workdir`, `done` extras and watch-field presence) with the factual
`bad-batch-mix`/`bad-background`/`bad-batch-background` strings, and the accepted forms
(homogeneous all-background/all-foreground batches, per-command batch `background`, task
`workdir`, `null`/false); the unknown-action test expects `unknown-action: action must be
exec, task or done, got: <x>` (with `job`/`subagent` legacy aliases still accepted); the bwrap
unit tests cover refusing an in-session/symlinked workdir or session
directory, and the extended `a_session_inside_the_workdir_is_bound_after_the_workdir` test pins
`hidden_paths`, the `LIMES_HOME == workdir` private-tree cases, the `--ro-bind /dev/null` file
bind, `keep.txt` not hidden, the work bind → home tmpfs → memory bind order and that the
session root is never bound (no new Rust test function, so Rust stays 266; the two timeout-fact
assertions extend the existing host tests). The **agent-kernel Freehand-alignment
(memory/overflow)** follow-up moves the LLM suite **21→23** (same 3 overflow checks plus the
second-overflow typed-error scenario, new labels; `context overflow keeps memory and retries
with a bounded request` = `yes|no|yes|yes|7`, transcript kept, bounded request view; second
overflow keeps memory, exits 1 with `the model call failed: context-overflow`, 7 requests and
no third attempt), and the loop's `[harness]` notes use the factual wire wording. Current
totals: **850** MoonBit (wasm 117 / js 111 / native 622; console **560**
unchanged), **266** Rust, **1979** shell checks; Node **151**, UI 111/1,593, golden 43, ADRs 37,
production files **94**, layer gate 7 `ok`/94/8 and security gate 6 ok/94 unchanged.

## v0.21.2 — MCP tool discovery

**2026-12-24.** Release on [v0.21.1](#v0211--person-flow-closure-patch) (ADR 0035; schema
stays v5, no migration; no new environment variable). See
[release notes](releases/v0.21.2.md) and [verification](verification.md).

- **Endpoint and button.** `POST /api/mcp-servers/{name}/discover` and the **MCP** card's
  **Discover tools** button run a bounded `initialize` → `notifications/initialized` →
  `tools/list` probe with the saved URL/auth/secret; JSON and SSE responses are read,
  `Mcp-Session-Id` and `MCP-Protocol-Version` are carried, and `nextCursor` pages are followed.
  Success saves the validated tools, refreshes catalogs and returns `200 {server, discovered}`;
  failures (400 missing credential, 404 unknown, 502 upstream/protocol, 500 save) leave the
  stored tools untouched. Adding/editing still makes no probe; there is no automatic/background
  discovery, resources/prompts, OAuth or persistent SSE client.
- **Bounds and audit.** 10 s per request, 4 MiB per response, 20 pages, 256 tools; discovery is
  audited as `mcp_server_update` (`ok` true/false); the credential is read only for this probe
  and the lease.
- **Verification.** `tests/mcp_console_tests.sh` adds end-to-end discovery checks (auth,
  session/protocol headers, pagination, SSE, JSON-RPC/401/no-credential/404 failures,
  disabled-server discovery, cross-page duplicate refusal, catalog refresh, audit);
  `console/server/mcp_discovery_wbtest.mbt` pins response/error/page parsing; wire tests cover
  the card button, refusal, in-place update and no list reload. Totals at the v0.21.2 tag are
  in its [release notes](releases/v0.21.2.md#verification); current main totals are in
  [verification](verification.md). CI/release green for main and the v0.21.2 tag.
  Test hardening: the server whitebox test request timeout moved from 5 s to 15 s after a
  loaded CI run timed out three `tool_control_wbtest` MCP requests (rerun and release verify
  passed).

## Loops: implemented and next
Loops, not a new runtime. Whole-task delegation and four opt-in profile harnesses are
implemented; the selector and consensus are the next designs.

**Implemented (experimental).**

1. **Delegate the root task.** With sub-agents enabled and more than one loop offered,
   `minimal` tells the model it may hand the whole task to another offered loop — spawn an
   agent task with the whole task as its spec, wait, return the child's summary. The human's
   set is unchanged, the host routes nothing, and `--allow-subagents` still gates the second
   model loop. The root stays on its launch component and its record says `minimal`; the child's
   record carries the chosen harness; nothing is hot-swapped
   ([ADR 0008](adr/0008-harness-selection.md)).
2. **`code`, `verify`, `research` and `code-moonbit` profiles.** Four components over the
   same loop and five imports, no WASI, built by `just kernel`; `limes:dev` carries all four
   and `LIMES_HARNESSES` names them. `code` writes and runs code, `verify` drafts and checks
   with commands/tests, `research` scopes/gathers/reads/cites, `code-moonbit` edits and checks
   MoonBit. `code`/`verify` need a toolchain-carrying image and writable workspace;
   `code-moonbit` has a Debian + MoonBit image (`just image-code-moonbit`) and a runtime
   check/install fallback; `research` has no typed embedding or retrieval import. None passed
   the bench gate.

**Next.**

3. **The selector.** A loop that chooses a loop when the model declines is a fallback, not the
   mechanism; it is unimplemented and conditional on the model declining often enough that a
   fallback pays for its own loop.
4. **Consensus.** Two loops agreeing means two model loops per turn; deferred until the
   single-loop arms show a gap that agreement closes, which no measurement shows today.

**The bench gate.** No new loop ships on a design argument. It enters as its own arm in
`bench/harness-arms.sh`, over the same tasks and model, and ships only if it beats `minimal` on
success, or matches it at lower cost, at the pre-registered bar; otherwise it stays a branch
and [limitations](limitations.md) says so. Code in the tree is not passing the gate: `code`,
`verify`, `research` and `code-moonbit` remain opt-in experiments until their arms run, and
the selector is conditional on the same measurement.
## Deliberately not built
- **A typed `tools` sixth import.** Not deferred — rejected on 2026-12-20 as not a clean design
  ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)): the constrained
  `limes-mcp` bridge already carries the protocol; a sixth import would duplicate registry,
  schema and allowlist policy in host and guest and tie every harness rebuild to MCP
  evolution. The five imports stay final; the bridge's one-shell-round-trip and
  gateway-reachability limits are accepted ([limitations](limitations.md)).
- **An approval step inside the loop.** It would make the harness decide, which Freehand's
  design refuses. The gate belongs in the environment: no credential, no route, a throwaway
  workspace, deployment files reviewed by a person.
- **A scheduler.** One root session per process; one human task is one agent boundary
  (optionally plus a sandbox); several tasks are several deployments. The console's `Launcher`
  starts them; the runtime does not schedule them.
- **Host bind mounts as the file UX, or live folder sync.** Rejected as the primary shape: a
  live host directory would break the workspace-under-state-root invariant, is unavailable on
  Kubernetes, needs per-runtime daemon path mapping, has no grant/revocation story, and leaves
  no diff to review. Local folders enter as an uploaded snapshot (P2 host bridge, ADR 0034)
  and results leave as artifacts/diff
  ([ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md)).
- **A credential issuer in the runtime.** Minting tokens is a platform property; the runtime
  consumes what it is given.
- **A memory compactor.** The model owns its memory; deleting stale context is its decision.
  The loop does not trim the transcript on provider `context-overflow`; it retries once with a
  bounded request view (system + recent messages) and a factual note, leaving the file
  unchanged (the earlier old-message trim fallback was removed).
- **A second execution boundary** is a provider decision, not a new runtime subsystem:
  [ADR 0009](adr/0009-execution-sandbox-split.md) (OpenSandbox / optional bwrap), with
  [ADR 0004](adr/0004-execution-boundary.md) as the original trigger analysis.
