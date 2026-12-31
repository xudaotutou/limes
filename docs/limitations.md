# Honest limitations

What is unsolved is stated here, not implied fixed. **Fixed in M0** means the fix and its regression are in
the tree (`tests/m0_regressions.sh`, in `just check`); **Deferred** means a decision not to fix yet, recorded
in an ADR. A verified fix moves to what it still does not cover.

The sandbox split ([ADR 0009](adr/0009-execution-sandbox-split.md)) is **provider-based since the 2026-12-13
update**: M0's defects are fixed with regressions, and a thin `SandboxProvider` SPI, OpenSandbox client and
local bubblewrap exist. The in-repo `sandboxd`/UDS backend was **removed** with its Compose profile, smoke and
tests: `LIMES_SANDBOX` is `local|auto|opensandbox`, and `uds`/`tcp` are startup errors. **Real OpenSandbox
integration is deferred (2026-12-20)** — client and mock tests stay; active sandbox work is local `bwrap`;
in-house Wasm workloads wait for a mature runtime (ADR 0028). No real provider runtime has been exercised from
this tree, so gates G1–G3 are open and the default still runs commands in the agent container
(`LIMES_SANDBOX=local`, Tier 0, `LIMES_LOCAL_SANDBOX=none`). Items the split would close say so: a plan and a
mock-tested client are not a property.

## On this page

- [Runtime, loop and sandbox](#runtime-loop-and-sandbox)
- [Tools, toolhost and Wasm](#tools-toolhost-and-wasm)
- [Sandbox providers and workspace isolation](#sandbox-providers-and-workspace-isolation)
- [Harnesses, UI and CI](#harnesses-ui-and-ci)
- [Console deployment and session files](#console-deployment-and-session-files)
- [Local host bridge (P2)](#local-host-bridge-p2)
- [Control-plane store and platform limits](#control-plane-store-and-platform-limits)
- [Session records, evidence and gateway](#session-records-evidence-and-gateway)
- [Console operation and socket launcher](#console-operation-and-socket-launcher)
- [MCP, edge and provider leasing](#mcp-edge-and-provider-leasing)

## Runtime, loop and sandbox

- **We pay for async ahead of the capability that needs it.** One root session per process leaves the ABI's
  headline benefit — many instances on one bounded thread pool — unused for concurrent roots. Sub-agents park
  on that pool; guest-side policy over `execute-stream` (below) is the other user. Cost at adoption: the
  component grew 96→184 KB (41.5 KB of that was the async runtime alone; ~253 KB now after the harness split
  and later additions) and the static host 11.2→12.7 MB (~13 MB now), plus a dependency labelled incomplete
  at adoption (Tier 1 in wasmtime 51; next bullet).
- **The async ABI is wasmtime's: Tier 1, but still moving.** Since wasmtime 48, `component-model-async` is a
  **default cargo feature**; the embedder still enables it (`Config::wasm_component_model_async(true)`).
  wasmtime 51.0.2 lists the async proposal as **Tier 1** (fuzzed); *"very incomplete"* now attaches only to
  off-by-default extensions (`error-context`, more async options, async-stackful, threading, memory64,
  fixed-length lists). Risk carried: the ABI can change; host stream/future gaps remain (no `close()` on
  producer/consumer traits, no cancel of a host-initiated future read, no graceful value for a cancelled host
  async call); per-store fiber cap 64 (`Store::set_max_fibers`).
- **Streaming command output is implemented, with limits.** `limes:agent@0.3.0` adds `execute-stream` (chunks +
  one terminal result); `limes watch` tails `<session>/log/live-command.txt` while a foreground command runs
  ([ADR 0027](adr/0027-streaming-observations-implemented.md)). Limits: the model still sees output only at
  turn end — the guest loop and harness react mid-command, not the model; a guest-built early-stop note uses
  the chunks it saw; the live log is best-effort display state (write errors ignored, can lag, removed at
  command end), and `limes watch` repeats the final command row after tailing. `stop_on` = literal substrings
  (≤16, each ≤256 chars, first match in list order); `hang_s` = no-output window, not a total runtime bound.
  OpenSandbox streaming/patterns/hang are mock-tested only, and the pre-registration stop race below applies.
  The MoonBit generator cannot handle `error-context` (`todo!()`); streams cannot combine with fixed-length
  lists; each concurrent stream consumes fibers against `max_fibers` (64). No console live view yet.
- **One container, one human task — until a deployment opts into a sandbox.** `limes` runs one root session; its
  tree (sub-agents) lives in that process; several tasks are several deployments, never a scheduler. Spend
  ceiling is the tree's; retries and log/restart stay per process.
  [ADR 0009](adr/0009-execution-sandbox-split.md) amends the unit to "one task, one session tree, one
  execution boundary": agent container/Pod plus optional sandbox container, Pod or provider sandbox. The
  default does not use it — today one container, `local`/`none`; provider is mock-tested only; bwrap is opt-in
  and unproven on a real runtime.
- **Process ownership is enforced, and that changes one workflow.** The host is a child subreaper and sweeps
  after every command: anything reporting the host as parent but belonging to no command is killed and reaped,
  so a `setsid` escapee no longer survives its parent. Narrower boundary: a process whose parent is *still
  alive* is not a stray yet — reclaimed when that parent exits (the group kill guarantees it) or at session
  end. A per-command cgroup or PID namespace would close that, at a cost rootless deployment does not justify.
- **The model's commands no longer share the host's PID namespace, when the host allows it.** Each command runs
  in its own user+PID namespace (`busybox unshare`, measured +1.38 ms/command), so a broad `pkill -f` can no
  longer signal `limes` itself — the incident that once killed a benchmark run. Inside, `id` reports `nobody`
  (uid unmapped); file ownership is unchanged. A host forbidding nested namespaces (some Kubernetes policies,
  older kernels) degrades to the shared namespace and `limes doctor` says so. Not separated: filesystem (same
  uid, same session directory) and network; those need a second sandbox —
  [ADR 0004](adr/0004-execution-boundary.md) has the cost, [ADR 0009](adr/0009-execution-sandbox-split.md) the
  decision (provider-based; gates G1–G3 open, no deployment passed yet).
- **The local bwrap mode is defense in depth, not a boundary.** `LIMES_LOCAL_SANDBOX=none` (default) wraps the
  old way; `auto` (recommended) uses bubblewrap when it probes usable, else degrades to the old wrapper
  instead of failing; `bwrap` asks explicitly. Active, it gives each command a minimal mount view — toolchain
  read-only; workdir and `<session>/memory` writable; session root, `meta.json`, `exec.jsonl` and the human
  directory unmounted — so the record and metadata cannot be read or rewritten. A nested CLI
  `LIMES_HOME=$work/.limes` is hidden with a fresh tmpfs after the workdir bind and only `memory/`,
  `log/tasks/`, `skills/` and catalogs are bound back inside; when `LIMES_HOME` *is* the workdir, the
  workdir itself cannot be hidden, so every existing private home tree (`sessions/`, `human/`,
  `audit/`, `files/`, `uploads/`, `workspaces/`, `ephemeral/`, `mcp/`, `tools/`) is hidden with a
  fresh tmpfs and existing `console.db`, `console.db-wal`, `console.db-shm` and `host-bridge.json`
  are replaced with a read-only `/dev/null` bind; the model's own files in the workdir stay
  visible. Hidden directories still appear as empty mountpoints, and home root files outside the
  known private list remain workdir content (the workdir is the model's own tree); a workdir
  entry whose name matches one of the private trees/files is hidden as host state even if the
  model created it, so a workdir separate from `LIMES_HOME` is the clean layout. Model-chosen task `workdir` is constrained inside the session workdir (no `..`, absolute
  outside, or symlinks) and bwrap also refuses a workdir inside/equal to the session or symlinked, so the
  workdir cannot be used to bind the session root or another host directory. Still not separated: same
  kernel (shared kernel bug; no seccomp, no cgroup CPU/memory/PID limit — `bwrap` has none, `nsjail` is not
  shipped); network is shared or gone. `LIMES_LOCAL_SANDBOX_NET=share` (default) keeps the host network
  namespace, so egress works *and* the loopback gateway stays reachable; `isolate` gives only `lo`, cutting
  both (an egress proxy is out of scope). Nested user namespaces and `--unshare-pid` proc mounts are often
  denied in a container: the host probes, omits what fails, and `limes doctor` reports what is in force.
  `LIMES_BWRAP` names the binary (agent image: Alpine `bubblewrap` ~72 KB; no nsjail). Production isolation
  remains the remote sandbox/provider boundary ([ADR 0009](adr/0009-execution-sandbox-split.md)).
- **Shell backgrounding is not a lifecycle.** `nohup cmd &` has no owner; the next sweep takes it. Deliberate:
  `task` is the managed way (handle, log, deadline) — a model that backgrounds with `&` finds it gone.
- **Agent bash basics: closed contract and remaining edges (2026-12-28).** The prompt and host now
  agree on what an `exec` is: a fresh `bash -lc` in the task workdir (`$PWD`, and `$LIMES_WORKDIR` on the
  local runtime; `cd` and environment exports do not persist), stdin closed (`/dev/null`; commands that wait for input hang
  until their timeout — use arguments, files or a heredoc), `timeout_s` default 120, combined
  stdout+stderr capped at 1 MiB with a `[output truncated at N bytes]` marker and ending in
  `[exit N]`. A plain or batch command that hits its deadline keeps the output it printed before it
  plus `[killed after Ns timeout]` and exit 124, matching `execute-until` and OpenSandbox; plain and
  batch commands close stdin (they previously inherited the host's stdin). `LIMES_WORKDIR` is set to the
  command's actual absolute workdir on the local runtime (plain, tasks, agent children). A shell or agent
  task honors `workdir`, which must stay inside the task workdir (relative, or absolute within it;
  created if missing; `..` and symlinks refused; agent tasks resolve it before recording the task): local
  shell tasks run there, remote shell tasks pass it to the provider as `cwd` (OpenSandbox; provider-defined,
  no local containment); spawn/wait/all show a shell task's log path as
  `$LIMES_SESSION_DIR/log/tasks/<id>.out`, which the model's shell can read (the bare relative path
  was not readable from the workdir). A single `exec` with `"background":true` is a plain shell task;
  `stop_on`/`hang_s`/`stream` with it are rejected as `bad-background` rather than silently dropped.
  **Unsupported fields are rejected, not dropped (2026-12-28):** `exec`/batch `workdir`/`env`
  (`bad-workdir`/`bad-env`), batch/task/done stop fields (`bad-batch-watch`/`bad-task-watch`/
  `bad-watch`), top-level batch `background` (`bad-batch-background`; per-command background
  still works), mixed background/foreground batches (`bad-batch-mix`), task/job/subagent
  `background` (`bad-background`), task `env` (`bad-env`), non-spawn task `workdir`
  (`bad-workdir`; it belongs on a spawn), done `workdir`/`env`/`background`, non-boolean
  `background` and non-string task `workdir` all return typed reasons. Watch fields on
  batch/task/background/done are refused by presence (including `null`/`false`/empty);
  `background:null` and `workdir:null` still count as absent.
  **Remaining edges:** `work.execute` and batch commands still take no per-command `workdir` or `env`
  (sending either is rejected; use `cd`/inline env or a task's `workdir`); a remote shell task takes an
  absolute POSIX sandbox `workdir` (trimmed, must start `/`; relative/Windows paths refused), passed
  as `cwd` with no local containment/creation, and the provider may ignore `cwd` or carry its own
  env (real OpenSandbox integration is deferred); agent tasks are always resolved locally (their
  `workdir` is contained inside the session workdir and is not forwarded as provider `cwd`, so under
  a remote provider their child commands use the provider's session cwd); `$LIMES_WORKDIR`/`$LIMES_SESSION_DIR` are set by the
  host only for local commands (a remote image may differ; only `$LIMES_TRANSCRIPT` is injected); a
  **local** background shell task that reaches its own `timeout_s` still ends as `Cancelled` on the
  wire (same state as an explicit cancel; WIT has no timeout state), but the timeout is now a
  durable host fact: its log ends with `[killed after Ns timeout]`, the task ledger end event and
  session journal `task.finished` carry `"timed_out": true` (absent for an explicit cancel/person
  stop; replayed from the ledger; `task all` records terminal facts like poll/wait/cancel), and
  the model still only sees the log marker + `Cancelled`
  state (journal/ledger are host/person facts); a remote provider reports its own timeout
  state/URL (OpenSandbox maps exit 124 to Done and no host marker/`timed_out` is appended); a remote `Task.at` is the provider's URL, not a readable path (local `at` is
  session-relative and displayed with `$LIMES_SESSION_DIR/`); output truncation keeps head and tail
  for plain/batch commands and only the tail for streaming ones; there is no PTY or interactive
  stdin, and `&` jobs are still not a lifecycle. The journal `task.requested` carries the requested
  `workdir` (null or string); the resolved directory is in a local shell task's `exec_log` and in an
  agent task's child command facts when it runs commands, not in `task.started`, and a remote
  provider `cwd` is not recorded. The prompt and wire errors state capabilities, defaults, bounds
  and facts, not workflow advice; the model/environment/fact split is the
  [Freehand check for the agent shell contract](architecture.md#agent-shell-contract). Tests:
  `tests/host_tests.sh` +31 assertions (stdin EOF on plain/batch, timeout partial output + marker
  on plain/batch without a blank line, shell-task workdir + `$LIMES_WORKDIR` parity, escaping
  workdirs rejected for shell and agent tasks, unsupported exec/batch/task fields including mixed
  batches and non-spawn workdir rejected with no command run and no task/agent session started,
  timed-out task log partial output + marker without a blank line, timeout `timed_out: true` in
  journal and task ledger, cancel log no marker and no `timed_out`, `journal` requested workdir,
  `task all` paths for finished shell/running/cancelled/agent tasks, all-background batch
  handles+logs, readable log path, background+stop rejection),
  `tests/local_sandbox_tests.sh` +15 bwrap assertions (task workdir/session-root/escape, nested
  `LIMES_HOME` hidden/home-state/transcript/workdir, and `LIMES_HOME == workdir` private
  trees/`console.db` hidden while the model's own file stays writable), one Rust unit test
  (`plain_exec_deadline_timeout_keeps_partial_output`), bwrap unit tests, and one kernel prompt
  test (including no-workflow-advice checks); current totals **850** MoonBit (wasm 117 / js 111 /
  native 622), **266** Rust, **1979** shell checks.
- **`limes` is ~13 MB of Rust** (static musl), the gateway ~2.6 MB of MoonBit per artifact (dynamic: musl in
  the image, glibc on host; dlopens `libssl.so.3`; image installs `libssl3`), each component ~250 KB (ships
  MoonBit's async runtime).
- **The transcript is rewritten wholesale every turn.** Fine at these sizes; a very long session would want a
  log-structured format.
- **Retries are one process's, not a tree's.** Rate limits and 5xx retry with backoff, honouring `Retry-After`,
  capped at 60 s (`LIMES_LLM_RETRIES`, default 3), but per process: no tree-wide retry budget. The **spend**
  ceiling is shared by the tree ([budget](../crates/host/src/budget.rs)); separate mechanisms.
- **The human's side is read-only to the session, and that is the wall.** Commands once inherited
  `$ORBIT_INBOX`, so `echo '{"pwned":1}' >> "$ORBIT_INBOX"` appended a `[human] ...` line — the model speaking
  in a person's voice. Changed: the variable is gone from the command environment (only `$LIMES_TRANSCRIPT`
  and `$LIMES_SESSION_DIR` remain; both inbox names are stripped even when exported); the host reads
  `<session>/human/inbox.jsonl` or `$LIMES_HUMAN_DIR/inbox.jsonl`; the shipped manifests mount that directory
  **read-only** into the agent container. Both manifests, `deploy/container/run.sh` (per-session dir under
  `$STATE_DIR/human/<session>`) and both launchers (`/human:ro`) set it. Remains: a hand-started runtime with
  no `LIMES_HUMAN_DIR` falls back to the session directory, where the model can write — the binary cannot tell
  a careful deployment from a careless one.

Fixed in M0 (regressions in `tests/m0_regressions.sh`): human bursts are consumed one line per delivery (the
old offset skipped lines `control.recv` never returned); delivery is at-least-once across resume via
`human.message` + a verified checkpoint (before it: not re-delivered; after it, or a stale/absent checkpoint:
byte 0, re-delivered on `--resume`; never dropped to avoid a duplicate; intake keys `limes say --request-id` /
`POST /api/sessions/{id}/messages` `request_id` dedupe only sequential retries, and hand-written `inbox.jsonl`
lines never dedupe); a message waiting at `done` is persisted and the summary returned when no turn remains
(no `stopped after N turns` loss); the transcript is re-adopted after `llm.complete` before every persist;
`stop` uses `host.pid`+`SIGUSR1` (a `<session>/stop` file does nothing and `limes stop` still stops a running
command; ADR 0009 removes the writable path once the session directory leaves the sandbox); commands lose
`LIMES_LLM_PROXY`, `LIMES_API_BASE`, `LIMES_MODEL`, `LIMES_HOME` and `LIMES_AGENT_COMPONENT` (mitigation only:
the binary and filesystem are still shared; the structural fix is ADR 0009's separate image/network
namespace); output is capped (default 1 MiB, configurable), marked in the text, with truthful `stopped_early`
(not hardcoded false); each sub-agent gets its own worker thread (`MAX_SUBAGENTS` was queue depth; four 1 s
sub-agents take about a second, and a sandbox wait does not block siblings).

## Tools, toolhost and Wasm

- **The Wasm-tool loop is closed, with person steps and these limits.** M1 shipped 2026-12-20
  ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md),
  [mcp.md](mcp.md#the-tool-loop-closed)); `tests/tool_loop_tests.sh` runs the end-to-end session in
  `just check`. Since v0.21.0 ([ADR 0035](adr/0035-person-console-registries-and-toolhost.md)) the
  console owns MCP servers and secrets in `console.db` schema v7 (the v7 outbox backs two derived projections — MCP catalogs and tool active directories) + the secret store, and manages
  the local toolhost from the dedicated image. What remains:
  - **Publishing is no longer the boundary; capability grants are.** Phase 1
    ([ADR 0033](adr/0033-model-proposed-tool-sedimentation.md),
    [mcp.md](mcp.md#model-proposed-tools-adr-0033-phase-1)) lets a model propose a tool via
    `limes_control`/`tool.propose`; pure-compute tools auto-activate (`session` scope by default;
    `LIMES_TOOL_AUTO_GLOBAL=1` → shared), while a capability request (full grammar: `fs.read`/`write`,
    `net.dns`/`connect`/`bind`, `env.from_host`/`required_from_host`, `env.set`, `process.spawn`, or any
    unknown key/subkey) waits for a person grant at `/api/tool-proposals` or in **Proposals**
    (grant/reject/revoke) — a capability/safety decision, not a judgment of the abstraction. The model
    cannot self-grant, widen scope, edit rows/grants/`mcp_servers`, reject/revoke or start a toolhost; no
    automatic capture, capability-gap counter or implicit `reusable` flag. Person-configured MCP servers
    (the **MCP** view / `/api/mcp-servers`) cover external servers and manual artifacts;
    `limes_control` and `limes_tool_*` are reserved.
  - **The model-proposed path has Phase 1 limits.** No auto-deopt, shell fallback/executor routing or workspace
    tools; no capability-grammar v2, partial narrowing or effective manifests; no `value_ref`/secret broker,
    multi-node, OCI signing/marketplace; no tool version upgrade/rollback beyond one row per `(name, version)`
    and one live name; no automatic tool use, recommendation, prompt injection or usage claims. **Proposals**
    (v0.19.1) is the only proposal UI: facts plus grant/reject/revoke — no quality judgment, ranking,
    auto-grant, edit form or bulk approval; the API is the automation path. **Freehand check**
    ([ADR 0033 §Freehand check](adr/0033-model-proposed-tool-sedimentation.md#freehand-check)): the model
    decides what to propose/call/retry; denials are facts, capability authority stays with the person; no
    automatic capture, auto-proposal, per-command approval or host rewrite. Quotas: 200 live (pending+active),
    64 pending; manifest ≤ 256 KiB, Wasm 1 B–32 MiB; reject/revoke keep DB rows and candidate artifacts as
    facts; revoke is DB-first and removes the active directory through the derived sync (stale-dir residual
    risk below). No pruning of tool rows, candidate artifacts or
    `control_events`. `GET /api/tools` stays the artifact view over DB `mcp_servers` rows with `artifact`
    metadata; DB tools are only via `/api/tool-proposals`. **Store ownership (ADR 0037 wave 5; active-dir outbox wave 6):**
    manifest validation and the candidates/active store live in `console/durable/tools.mbt`
    (moved from `console/launcher`); the toolhost remains runtime and reads `<home>/tools/active`
    read-only. Wave 6 makes the active directories the **second outbox-backed projection**
    (`sync_tool_active`, target `tools/active`; schema stays v7): DB active rows decide the desired set,
    candidates are authority for artifact bytes, active dirs are derived/non-authoritative and sync at
    activation/revoke/startup/reconcile; `read_tool_candidate_artifact` validates a candidate for
    operator grant; `sync_active_tools` removes stale/orphan/hidden entries, requires the candidate
    manifest `name` to equal the desired active name (mismatch is a per-tool error with last-good
    preserved), materializes desired tools atomically, preserves last-good dirs on per-tool failure and
    refuses symlinked roots. Active-dir mutations/syncs (grant, auto `propose_and_activate`, revoke,
    reconciler sync group, startup refresh) serialize on the package-level **process-local**
    `@async.Mutex` `tool_active_lock`, acquired before the pending/live status check (concurrent second
    grant → one 200, one 409; stale DB snapshot cannot re-materialize a revoked tool or mark newer rows
    done; failed activation rolls back from the DB active set, not blind remove-by-name). **Residual
    risks:** a persistently failing active-dir removal after a committed revoke can leave a stale
    directory that a hot-reloading toolhost may still serve until a boundary/reconcile succeeds (catalog
    no longer advertises it; failed fact visible; person can retry); last-good active bytes for a
    DB-active tool can still be served while its candidate read fails until repair; `lstat` errors other
    than not-found are treated as `Unknown`/absent (host-FS EACCES/EIO edge; a sync could mark done with
    inaccessible remnants); a failed startup sync does not block the existing lazy toolhost start (stale
    dirs may keep/start it); candidate read is lstat-then-read (host-tamper TOCTOU); the toolhost scans
    hidden/symlinked entries (pre-existing); the lock is process-local only (one console process per
    home; no cross-process lock); the pre-existing toolhost
    start/stop-before-row gap remains outside the outbox; manifest validation living with the durable
    store rather than core is target-placement debt; capability policy/grants stay in server/core.
  - **Serving, config and call path limits.** Locally the console's socket launcher runs one managed
    `limes-toolhost` container from `LIMES_TOOLHOST_IMAGE` (default `limes-toolhost:dev`; released as
    `ghcr.io/xudaotutou/limes-toolhost`), active dir `<host_home>/tools/active` mounted read-only at `/tools`,
    `serve --tools-dir /tools --listen 0.0.0.0:19876`, no host port, on `limes-console-net`. It has no
    DB/compiler/key and never reads `console.db`; `POST /mcp/<name>` serves one tool (wrong `params.name` →
    JSON-RPC -32602; unknown `/mcp/<name>` → HTTP 404); `/mcp` serves all valid tools for debug/compat;
    invalid/duplicate entries are skipped with a warning. If the image is missing or the container is
    stopped, the status is `failed`/`stopped` with a `detail` sentence and DB tools stay recorded/granted but
    `served:false` (not listed/callable; gateway lease HTTP 403). `LIMES_TOOLHOST_URL` is only an **external
    override** (mode `external`, no start/stop; unset otherwise uses the managed container). `limes_control`
    needs `LIMES_TOOL_PROPOSALS` on plus `LIMES_LAUNCHER_MCP_INTERNAL_URL`, and its lease needs
    `LIMES_MCP_INTERNAL_TOKEN`; proposals off or self URL unset → HTTP 403. Toolhost outage = MCP upstream
    error, not session failure; the status is a reported fact, not a health supervisor. `limes_control` and
    DB tools never get a host port; a host toolhost bound to `127.0.0.1` is unreachable from a gateway
    container; the container toolhost binds `0.0.0.0` inside the private network and must never be published.
    **K8s toolhost management and skill delivery are out of scope this iteration:** the K8s toolhost stays
    the separately applied `deploy/toolhost-k8s.example.yaml` Deployment/Service (`LIMES_TOOLHOST_URL` set),
    with its local dev tag unchanged; the console reports `unsupported` for managed K8s toolhost actions. Each
    call is one shell + CLI round trip; the typed `tools` sixth import was rejected
    ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)) and the five imports stay
    final. `LIMES_TOOLHOST_STATE` (or `LIMES_TOOLHOST_STATE_DIR`, using `<dir>/idempotency.json`) persists
    idempotency records across restarts. The **console-managed local container** mounts `<home>/tools/state`
    (0700) read-write at `/state` and sets `LIMES_TOOLHOST_STATE=/state/idempotency.json` (it runs as the
    launcher user; the root bootstrap hands the state dir/file to that user, rootless Podman gets `keep-id`,
    and a running container without the state bind/env/user is replaced), so started/finished/unknown facts
    survive container recreate; back up `tools/state/` with `tools/`. It still records facts only and never
    auto-retries an unknown outcome; losing or restoring `tools/state` without the matching `tools/` loses
    idempotency history (a key is not reconstructed as started/finished). A hand-run or external toolhost
    sets its own env/volume; without one, records last only for that process/container lifetime. There is no
    automatic retry, pruning or cleanup of idempotency records.
  - **The builder is `limes:code-moonbit` only.** `limes:dev` has no `limes-forge` or MoonBit toolchain;
    `limes:code-moonbit` is still not published by `release.yml` (no GHCR tag), so a deployment builds it out of
    band. The toolhost image is published (`ghcr.io/xudaotutou/limes-toolhost`) and also built locally as
    `limes-toolhost:dev`.
  - **The `forge` grant is best-effort, not a boundary.** `LIMES_ALLOW_FORGE=0` refuses a command whose first
    token is `limes-forge` (basename match); it does not scan the whole command or remove the binary. The
    builder image is the real gate: a shell-enabled session there can build regardless of the grant;
    `LIMES_ALLOW_SHELL=0` plus the constrained `limes-mcp` bridge keeps a tool-first session to one command
    shape.
  - **Not built:** a marketplace, OCI publication/signing ([ADR 0019](adr/0019-oci-artifact-distribution.md)),
    per-session toolhost sidecars, and MCP OAuth refresh custody / a stateful SSE client
    ([mcp.md](mcp.md#phase-2-what-is-deliberately-missing)).
- **Person-managed registries, secrets and skills have v0.21.0 limits (ADR 0035).**
  - **Registries are the console's, not files:** providers, MCP servers, skills, secret metadata and the
    toolhost singleton are in `console.db` schema v7; secret values are files in the console secret store
    (`LIMES_CONSOLE_SECRETS_DIR`; local `/config/secrets`), and DB/audit/catalogs hold only
    `credential_ref` ids. The old `LIMES_PROVIDER_CONFIG_FILE`/`LIMES_PROVIDER_SECRETS_DIR`,
    `LIMES_MCP_CONFIG_FILE`/`LIMES_MCP_SECRETS_DIR`, `LIMES_PROVIDER_KEY_FILE`/`provider.key` requirement and
    local `LIMES_LAUNCHER_SKILLS_CONFIGMAP` path are **deleted, not migrated**: there is no import from v4
    file registries, and a fresh DB ends at `user_version = 7`. Rapid-iteration decision; retrofitting old
    files is not supported. No multi-user/RBAC; `LIMES_PERSON_LABEL` is attribution only.
  - **Secrets are write-only and single-store.** `GET /api/secrets` returns metadata + fingerprint, never a
    value; there is no reveal, rotation history, versioning or automatic cleanup of secrets orphaned by a
    credential change. The **Secrets** view lists metadata, creates write-only values and deletes unreferenced
    ones (a referenced secret refuses deletion with 409); provider/MCP forms use the shared credential modes
    `keep`/`new`/`existing`/`clear`, so rotation can store a new value or point at an existing secret, but there
    is still no reveal or history. `console/durable/secrets.mbt` is the **sole production secret-value
    reader/writer** (ADR 0037 wave 5): writes/deletes happen only from the person-authenticated registry
    API (explicit person action), reads only through core's `SecretReadPort` for gateway leases and the
    person-triggered MCP discovery; the model cannot call it, there is no new route, and values never
    enter the DB, audit, logs, argv, catalogs or error sentences. Missing/invalid-id/symlink/
    non-regular/no-dir errors never include the secret-file path (and idempotent missing delete returns
    `Ok`), but some underlying `x/fs` errors on read/write/chmod/rename/delete may include the
    operation path, and secret-directory setup errors quote `<secrets_dir>`. The DB and secret store must be backed up and protected together: a DB restored without the store leaves providers/MCP
    servers without credentials (lease failures are clear, not silent). There is no encryption at rest beyond
    file permissions (`0600` files, `0700` dir) and the console token is still the only gate.
  - **MCP discovery is explicit, not automatic.** Adding/editing a server stores URL/auth/tools (tools may be
    `[]`) without a network probe; **Discover tools** (`POST /api/mcp-servers/{name}/discover`) runs a
    person-triggered `initialize` → `notifications/initialized` → `tools/list` probe with the stored credential
    (JSON or SSE, `nextCursor` pages, bounded to 10 s/request, 4 MiB/response, 20 pages, 256 tools) and saves the
    result. There is no discovery on create, no background refresh/health check, no resource/prompt/notification
    discovery and no OAuth refresh; a server that is down fails discovery with a sentence and keeps the stored
    tools. MCP server allowlists, reserved names (`limes_control`, `limes_tool_*`), URL/tool/artifact validation
    are enforced at the API, and an `artifact.name` already used by another enabled server is refused (`409`);
    an invalid update is refused and keeps the prior row. `artifact.visibility` is display metadata only — the
    `sessions` allowlist is the authorization. A non-empty `auth_header` with no credential can be saved
    (preconfiguration) but discovery/lease fail clearly until a token is added; leave the header blank for a
    public server.
  - **Credentials may be configured before they exist.** A provider can be saved without an API key (the UI
    shows `API key: not set` and the first enabled provider still auto-defaults); model calls fail clearly
    with “has no credential configured” until a key is added. Secret values live in the console secret store
    outside `<home>` (`/config/secrets` locally; the `serve` fallback is the sibling `<home>.secrets`).
  - **Per-session policy is keyed by id and has no per-session cleanup.** `provider_sessions` overrides and
    MCP allowlist entries are not validated against session directories, and `DELETE /api/sessions/{id}` only
    stops the containers (session records are kept as evidence; retention prunes only `ephemeral/`). Rows
    therefore remain for stopped sessions; disabling/deleting a provider clears its overrides, deleting an MCP
    server clears its allowlist, and an allowlist is edited on the server to remove a session.
    `GET/PUT /api/sessions/{id}/provider` works for any valid id; only enabled providers are offered or
    accepted as overrides.
  - **Skills come only from Git import.** `POST /api/skills/import` clones one `https`/`http`/`file`
    repository (no SSH; console Git-token rules), validates `SKILL.md` frontmatter (`name`/`description`) at
    the root and `skills/*/`, and copies bytes to `<home>/skills/<name>/`. Limits: names match
    `[a-z0-9][a-z0-9_-]*` (≤64 bytes), description ≤2000 bytes, 4 MiB/file, 16 MiB/skill,
    256 files/skill, no symlinks/special files. `PUT /api/skills/{name} {enabled}` enables/disables a
    skill: disabling moves `<home>/skills/<name>` to the hidden `.disabled-<name>` directory that the host
    scan skips (so it is not delivered), enabling moves it back; the row records `enabled` and the move is
    undone if the DB update fails. A re-import replaces the same name in the enabled location and writes
    `enabled = true` (a disabled copy is replaced/re-enabled); the UI's **Update** action prefills the
    import form for that skill. Multi-skill import preflights every target (enabled and disabled), backs up
    existing directories and DB rows, and rolls back every earlier skill if a later placement/DB write
    fails; delete stages the directories as hidden `.deleting-*` names, deletes the DB row, restores the
    directories if the DB delete fails, and only then removes the staged bytes. Cleanup of hidden
    `.stage-*`/`.rollback-*`/`.deleting-*` directories is best-effort after a failure: a leftover is never
    mounted or indexed by the host (dot directories are skipped) but stays on disk until removed. There is
    no per-skill editor, no edit/rename UI, no other source kind, no automatic index refresh beyond the
    host's once-per-run scan into `<session>/skills/index.json`, and no prompt injection or model write
    path. Local/socket sessions mount `<home>/skills` read-only at `/skills`; **K8s skill delivery is
    unchanged/out of scope** (the old ConfigMap path is not used by local flows). Compose keeps its own
    `SKILLS_DIR` bind for console-less single-session runs.
  - **Toolhost lifecycle is local-only.** The managed container is started/reported/stopped/restarted by the
    local socket console; status is the last real state observed (startup, on-demand, actions), not a
    continuous health loop. Starting reuses a running owned container only when its image and network match;
    a stale console-managed container is replaced and a foreign same-name one is refused. A missing image is a
    soft `failed` with a build hint; the console keeps running.
    `LIMES_TOOLHOST_URL` external mode leaves lifecycle to the person; K8s managed mode reports
    `unsupported`. There is no automatic rematerialization of active tool dirs if the state root is restored
    without `tools/active`.
- **Wasm workloads are not supported and are not being built in-house.** No artifact model, `run_module`/WASI
  policy, fuel/epoch or module supply chain; **ADR 0028** defers P0–P4 for a mature open-source runtime; the
  security rule (never reuse the agent's five-import linker; separate process/container; WASI-only;
  digest/preopen/fuel) and adoption checklist are in [Wasm workloads](wasm-provider.md). No Wasm-workload
  provider code exists. Wasm is a language/runtime boundary, not a kernel boundary: wasmtime (embedded for the
  loop, separate for tools) disclosed critical sandbox escapes in 2026 (CVE-2026-115889 / CVE-2026-115893).

## Sandbox providers and workspace isolation

- **The OpenSandbox provider is a client, and only a mock has ever answered it.** Real integration is deferred
  (2026-12-20); client and mock tests stay. `LIMES_SANDBOX=opensandbox` (or `auto` with `OPENSANDBOX_ENDPOINT`
  set, else `local`) creates one sandbox per session tree via a lifecycle server, runs through `execd` (SSE,
  `stop_on`, `hang_s`, `execute-stream`/`interrupt`, `execute-many`, background commands with a log cursor),
  and deletes it at session end; an unreachable configured provider fails the run. Missing or unproven:
  - **A stop can miss a foreground command before it is registered.** The execution id is registered only after
    parsing the command's `init` event; a `cancel_session` between `POST /command` and that moment finds
    nothing in flight and interrupts nothing (returns 0; the command runs to its timeout). Stops after output
    starts are covered; the unit test waits for registration before cancelling.
  - **No real server has run.** Conformance is against an in-test mock; gates G1 (single host:
    create/exec/files/volumes/network) and G3 (K3s + agent-sandbox + gVisor/Kata + PVC) are open. A deployment
    must pin server/execd image versions, set `OPENSANDBOX_*`, and run `scripts/opensandbox-poc.sh` plus
    `deploy/opensandbox/` on the target first; the lifecycle server is an extra control plane (if down, no new
    sandbox, though running `execd` keeps executing).
  - **PVC/named-volume mode is written but unproven.** The client builds `pvc` volume requests
    (`OPENSANDBOX_WORKDIR_PVC` / `OPENSANDBOX_MEMORY_PVC` + `_SUBPATH`; legacy host paths supported;
    `createIfNotExists=false` by owner default) and `deploy/opensandbox/` mounts the claims, but no real
    server or cluster has accepted one: until G1/G3 pass, workspace and `memory/` sharing still needs its PoC.
  - **No task-log path contract.** A background command's output lives in `execd`; `Task.at` is an execd URL
    (`.../command/<id>/logs`), not a path a command can `cat`, and the WIT has no log-read call — `task_logs`
    is host-side and not exposed to the model. So `tasks.spawn` gives a handle and state, not readable output.
    Phase A.
  - **Secure runtime is pass-through, not proof.** `OPENSANDBOX_SECURE_RUNTIME` is forwarded to the create
    request, and capability `isolation` is only what the deployment named; whether a server accepts a
    per-sandbox gVisor/Kata override is unverified. Tier 3 remains G3; do not infer it from a Kubernetes
    runtime alone.
  - **The profiles are static templates.** `deploy/opensandbox/` was validated syntactically, not run; rootless
    podman uid mapping (same-path host binds) and the provider's Kiri/Docker API compatibility need the
    target-machine PoC (the local Kiri 0.3.3 console smoke did not exercise it); the Compose profile shares a
    host root at the same absolute path and needs it writable by uid 1000.
- **A disposable workspace is the default only where the console starts the session.** `run --ephemeral` copies
  the tree in and returns a diff, so `rm -rf` costs the copy. But the *source* is still reachable by absolute
  path unless mounted read-only, and a large tree pays the copy cost; a session ignoring `$PWD` that writes to
  `/work/...` writes the real tree when that mount is writable. `compose.ephemeral.yaml` mounts the seed
  read-only — the physical guarantee, not a procedural one. Console launchers always mount the seed read-only;
  `deploy/container/run.sh` keeps it writable by default (`EPHEMERAL=1` switches it), because "work in this
  directory" is that script's bargain.
- **Gateway request redaction protects the model provider, not the sandbox.** With `LIMES_GATEWAY_REDACT=1` the
  gateway replaces secrets with placeholders in model requests before forwarding and restores them in the
  reply, so a key pasted into a prompt or tool output does not reach the provider. It is a best-effort
  detector over the model's request body (not MCP tool arguments; no proof nothing was missed) and does not
  stop a shell command that already holds a secret from exfiltration; keeping credentials out of the sandbox
  is a separate boundary. The mapping is in gateway memory only: a restart loses it and the next request masks
  afresh.
- **Workspace hygiene is a step, not a boundary.** `scripts/workspace-scan.sh` reports the credential files it
  knows (`.env*`, private keys, `.npmrc`, `.git-credentials`, cloud credential files, key material, tokens in
  `.git/config`, sockets) before a container starts; `STRICT=1` refuses to start. It is a scanner: an
  unrecognised secret, or a workspace mounted by other means, is not covered.

## Harnesses, UI and CI

- **A harness is chosen at delegation time, and that is the only time it is chosen.** No hot swap: a session
  keeps the loop it started with, a subtask the loop it was delegated with. `LIMES_HARNESSES` is a launch-time
  list of files — no registry, signature policy or pull. Only `LIMES_AGENT_SHA256` pins a component (the run's
  own); a second harness loads without its own digest pinned — though every record carries the digest that
  ran, so a wrong harness is visible afterwards. The claim that model-chosen harnesses beat a fixed one is
  **not measured yet**: machinery and `bench/harness-arms.sh` exist; the numbers do not.
- **The loop choice reaches the root only as a prompt, the new profiles are experimental, and the selector is
  not built.** Whole-task delegation is a capability notice in `minimal`'s prompt, not a new component,
  import, host route or root loop: it needs `--allow-subagents` and another offered loop; the root keeps its
  launch component (`meta.json` records `minimal`) and the child records the harness it ran. Nothing is
  hot-swapped. `code`, `verify`, `research` and `code-moonbit` are components over the same loop and five
  imports, built by `just kernel`, pass the import audit, but are opt-in experiments.
  - **`code` and `verify` need a toolchain image; `code-moonbit` has one.** A harness is policy over the same five
    imports and cannot install a compiler or test runner; `limes:dev` ships bash and coreutils rather than a
    toolchain. Those loops need a deployment image this repository does not ship, and a workspace writable
    where the toolchain expects. `just image-code-moonbit` builds a Debian + MoonBit image (~490 MB) for
    `code-moonbit`; on the default image the profile checks for `moon` and falls back to installing the
    official toolchain at runtime, which can fail offline and is not persisted across a container restart.
  - **`research` has no typed embeddings.** No `memory.search` or retrieval import, no embedding call through the
    gateway; the loop reads files and pages with ordinary commands and MCP — not the capability the name
    promises.
  - **The selector and consensus are not implemented.** Choosing a loop when the model declines is a fallback, not
    the mechanism. Consensus would run two loops over one task, doubling model spend and charging the tree
    budget twice; no measurement shows the agreement is worth it.
  - **None of the four profiles has passed the bench gate.** Machinery exists; numbers that would justify calling
    them an improvement do not.
- **`just bindings` output ordering is not stable.** wit-bindgen emits the same code in a different order
  between runs, so regenerating churns `kernel/gen*` and `kernel/interface/` with reorder-only diffs. Validate
  the component afterwards; do not read a reorder as a semantic change.
- **The provider key is long-lived.** Unreachable from the sandbox, but still a long-lived secret in the
  deployment: model providers do not mint per-session tokens. "Exposure eliminated" is the honest claim, not
  "key eliminated".
- **Real-runtime verification predates the containerized console, and one provider was a local HTTP mock.** On
  AlmaLinux 9.9 with Kiri 0.3.3 the earlier host-native console ran against an HTTP mock at `10.99.0.2:18080`
  (non-root `orbitprobe` uid 1000 reached `done` with meta/transcript/events, audit rows and chained
  `home/audit/usage.jsonl`; root with `1000:1000` and `LIMES_LAUNCHER_USER=0:0`; gateway HTTPS on glibc +
  Alpine/Kiri smokes). The **containerized Linux bootstrap** is covered by fake-Engine tests and the
  Docker/CI-only `tests/console_container_tests.sh` (skips without Docker/images) but has **not** been
  recorded on a real local Docker/Podman host from this tree. Still unverified: a real model provider over
  HTTPS (the provider was a local HTTP mock), real Docker/Podman/kubectl runtimes, Kubernetes or the parked/archived Kiri k3s
  channel ([archive/k3s](../archive/k3s/README.md)), a desktop browser opener, Windows, installers/signed binaries.
- **All views use the Luna CSS Style API, but rendering is still unproven and the sheet is runtime-generated.**
  `ui/site/index.html` is a **1,831 B** base/token layer only (11 selectors, 39 declarations), with no view
  selector, `@media` block or keyframe in the shell; views (incl. P2 panels, the v0.21.0 registry/Secrets/
  Retention views and the session provider control) use the API in `styles.mbt`, `shell_styles.mbt`,
  `files_styles.mbt`, `bridge_styles.mbt` and `registries_styles.mbt` (five modules, 260 styles / 251 helpers).
  The generated `#luna-css` sheet at v0.21.2 is **8,678 B** / **291 atomic selector rules** / **22 media
  blocks**; it is produced at runtime once before first render, not statically compiled; `luna css compile`
  (Node 24 build step) is a measured-only option (earlier ~45 KB recovery for the pilot only), and there is no
  JS minification/code-splitting or further style-runtime trimming. The page is mounted once and updated
  fine-grained via `ui/src/components.mbt`; `build/ui/app.js` is **1,767,609 B** on main after v0.21.2
  (v0.21.2 tag: 1,746,880 B; v0.20.0: 1,423,796 B; v0.19.3: 1,248,737 B). The jsdom wire test proves DOM/rules, not real-browser
  rendering, layout or focus; a Playwright pass remains missing (item 8 in
  [roadmap](roadmap.md)).

- **CI/release: tags run only `release.yml`, and some checks are main/PR CI only.** Since v0.19.3 `ci.yml` no
  longer triggers on `v*` tags, so protection/ruleset required checks must use the new job names (`test`,
  `ui`, `integration`, `packaging` for CI; `verify`, `artifacts`, `integration`, `publish` for release).
  Release covers the offline suite, console smoke/golden, the toolhost image build + fixture smoke, UI
  bundle + wire test, Rust integration/edge/launcher, the runtime/console/toolhost images and the container
  console/socket-launcher smoke; the **`limes:code-moonbit` builder**, the slim local console variant and
  `just bindings` remain main/PR CI only, and a tag relies on main CI at that commit. v0.21.2 publishes the
  toolhost image from `release.yml` (verify/artifacts/publish) and CI `packaging` passes
  `LIMES_TOOLHOST_IMAGE=limes-toolhost:dev` to the container smoke. **P2 adds no new job or workflow
  change:** `just bridge-test` is inside `just check`, the Node bridge/launcher suite runs in CI `test` +
  release `integration`, and the container smoke's `host_bridge` assertions run in CI `packaging` + release
  `publish`;

## Console deployment and session files

- **The containerized console + socket launcher is the deployment shape, and these are its limits.** The
  `limes-console:dev` console container mounts the runtime socket and can create/remove containers with
  host-level authority; its token is a root-equivalent bearer credential visible in the container environment
  (`docker inspect`); there is no TLS in the console process. `setup` resolves a Docker-compatible socket and
  checks both images; `start` creates the console container. **Kiri on Linux needs an explicit
  `--socket`/`LIMES_CONSOLE_SOCKET`** (`tools/limes-launcher` covers Windows/Kiri and macOS; Linux uses the native entry). The socket launcher accepts
  only workspaces under the state root (`<home>/workspaces/<session>`). Soft stop (`kill?signal=SIGUSR1`;
  `limes` is PID 1) is covered by fake-Engine unit tests and the CI container smoke
  (`CONSOLE_CONTAINER_TESTS_REQUIRE=1` makes that phase required in CI); no live soft-stop run on
  Docker/Podman is recorded from this dev container. **One live Linux+Kiri run is recorded**
  (2026-12-26, Alma9/Kiri 0.3.3): a root-bootstrap `limes-console setup --runtime kiri`/`start`
  container, P2 bridge, seeded provider, `POST /api/sessions` agent+gateway pair, console lease,
  mock provider call, ledger write and `down` (see [verification](verification.md#real-runtime-evidence-not-part-of-just-check));
  Docker/Podman, rootless/rootful Podman, macOS and Windows/WSL remain live-unverified. **Kubernetes soft stop remains 501.** `start` creates
  `limes-console-net` with label `limes/console-network=limes-launcher` and refuses a same-named network with a
  missing or different label; it refuses `$HOME` itself, `/`, `/root` and `/tmp` as the state home. Root bootstrap
  (rootful Podman, Docker or Kiri) runs the console container as `0:0` with the chown rules and no `keep-id` or
  group-add; a non-root bootstrap runs as host `uid:gid` with the socket group on Docker, the socket group **and**
  group `0` on Kiri (the bind-mounted socket appears `root:root` `0660`), and rootless Podman `keep-id` (also on
  the session agent and gateway); rootful Podman omits keep-id everywhere. The root-vs-non-root Podman split is
  inferred from the bootstrap user, not by probing the daemon: a non-root bootstrap against a rootful Podman daemon
  is not auto-detected and needs the root bootstrap or explicit user/socket setup. Rootless Podman `keep-id` and
  non-1000 host users are unit-tested, not live-verified. Legacy host-CLI launchers (`local`/`kiri`/`docker`/`podman`)
  stay for compatibility and tests only.
- **Session file I/O is P0/P0.1/P1a/P1b (plus P2 below) — uploads, Git repositories, Projects, human files,
  artifacts, patch export/push and host-owned facts — with these limits.** Since 2026-12-21
  ([ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md)); full contract in
  [local-first](local-first.md#files-and-outputs). Absent or unproven:
  - **File sessions require `allow_shell: true` — explicit person consent.** No file API: reads/writes go only
    through `work.execute` (`bash -lc`). Attaching files never ticks **Run commands**; the person ticks it,
    Create is blocked until they do, and removing the last file resets it (P0.1). Tool-first + `sources` →
    400; grant `fsRead: true`, `fsWrite = allow_shell` (closes the old `fsWrite: false` gap,
    [ADR 0017](adr/0017-tool-artifacts-and-toolhost.md) update). A future tool-first file path would be an
    person-configured **workspace-files MCP capability**, not a sixth import; tool-first sessions cannot read
    sources, `/human/files/…` or `/human/project.md`; `git` is a console dependency.
  - **Sources are fixed at creation.** No mid-session add/remove; materialization failure starts nothing, and
    launch failure rolls the seed back and keeps staging for retry.
  - **Repository sources and Projects are P1b, deliberately narrow.** One source mode per session (uploads, one
    Git repo or one Project); mixed → 400. URLs `https`/`http`/`file` only (no `ssh://`/`git@host:path`,
    `user@host` credentials, leading `-`, multi-repo; `file://` for tests); refs branch/tag (`--depth 1`) or
    7–40-hex (≤200 bytes; traversal/`//`/leading `-`/`.lock` rejected); seed cap
    `LIMES_MAX_SESSION_SOURCE_BYTES` (128 MiB incl. `.git`), clone/push timeout 120 s; `.git` excluded from
    `workspace.diff`; rules in [local-first](local-first.md#repository-sources-git-p1b). Projects are
    `{name, repo_url, ref?, instructions}` templates (`prj_<24 hex>`) via `/api/projects` and the Projects
    view (list/create/delete/use; no edit; no live/shared checkout; `project_id` in the launch record, not a
    DB FK). A project session writes `project.md` to `<home>/human/<session>/` (read-only `/human/project.md`
    with the claim; without it the session starts but the Pod cannot see it — no refusal); instructions are
    environment input, never prompt injection, DB-stored or host-rewritten. Deleting a project removes only
    the row (sessions keep repo/seed/`project_id`/`project.md`; remote branches untouched). Tokens: credential
    boundary; errors redacted.
  - **Export is the patch; push is a person action; PR/force/SSH/bundle are not built.**
    `GET/HEAD /api/sessions/{id}/export/patch` returns `workspace.diff` as `limes-<id>.patch`
    (`text/plain; charset=utf-8`, attachment, `nosniff`; unaudited; 413 over 16 MiB). 404 only before the host
    writes the diff; a finished no-change session has an empty diff, so `/diff` and `/export/patch` return
    **200 with an empty body**; not `git format-patch`; a zip bundle is future.
    `POST /api/sessions/{id}/push {branch?}` (person, finished repo session) commits in
    `ephemeral/<session>/work` (author `Limes <agent@localhost>`, message `limes: session <id>`) and pushes
    `HEAD:refs/heads/<branch>` (default `limes/<session>`) **without force**; seed/diff/source row unchanged.
    409: non-repo, running, missing work copy, no changes beyond base (no remote branch), remote/auth/push
    failure; 400 bad body/branch; 500 missing `git`, token-file error or internal. **No force push,
    PR/`gh`/provider API, GitHub App, branch-protection, SSH or model push**; the remote branch is durable
    (not backed up).
  - **Human files are not sources; P1a is deliberately narrow.** Attach to a **running** session
    (`GET/POST /api/sessions/{id}/human-files`; `POST /api/uploads` → `PUT …/content`; UI **Attach file**);
    the agent reads read-only at `/human/files/<relpath>`. Dirs `0755`, files `0644` (readable by a
    different-uid agent); **not secret** like the `0600` state; `/human` is read-only to the agent,
    launcher-only writer, no overwrite. No seed copy, no `sources` row, no restart, **no automatic message** —
    the person names the path. 409: not running / existing name / full channel-or-total; 413 over-limit; they
    share source limits (per-file `LIMES_MAX_UPLOAD_BYTES`, count `LIMES_MAX_SOURCES`, total
    `LIMES_MAX_SESSION_SOURCE_BYTES`). **No delete, rename or overwrite in P1a**; persist across
    `down`/`DELETE`; retention prunes only `ephemeral/`; K8s needs `LIMES_LAUNCHER_HUMAN_PVC` /
    `limes-human-channels` (console `/state/human`; 501 on missing/mismatched `human_claim`). Only a shell
    session reads `/human/files/…`; list unaudited; attach audits `human_file` (seventh action).
  - **Model-declared artifacts are an optional manifest, not an MCP tool.** `record_artifact` is a model-written
    `outputs/artifacts.json` in the workspace copy (the toolhost has no workspace mount); a call form is
    future if a workspace capability lands. Declared paths elsewhere become `from: "declared"`; under
    `outputs/` they replace `from: "outputs"`. Model-authored input: optional, 256 KiB cap (larger → ignored,
    no error), entries capped at `LIMES_MAX_ARTIFACTS`;
    malformed/invalid/duplicate/missing/non-regular/symlink/outside entries and the manifest itself are
    skipped tolerantly; titles >200 UTF-8 bytes skipped. A declared file over `LIMES_MAX_ARTIFACT_BYTES` fails
    with `too_large: artifact "<path>" is N bytes; the artifact limit is M bytes`; count conflict applies.
    Rows/bytes are host-owned; the manifest is never instructions or proof a person kept a file. `outputs/`
    and pin work without it.
  - **No host mounts or live sync; local folders are a snapshot, not a mount.** Files enter through the two-step
    upload API; a local folder is copied in by the P2 bridge's picker (below) and written back only on
    explicit save. No bind mount, no live sync, no mid-session source change, no arbitrary browser path;
    remote/K8s consoles have no bridge (`host_bridge: null`). See
    [Local host bridge (P2)](#local-host-bridge-p2).
  - **K8s needs shared session-storage and human claims.** Sources require `LIMES_LAUNCHER_STATE_PVC`, console
    `/state/workspaces` + `/state/ephemeral`, and Pod `/work` from `subPath: workspaces/<session>`; otherwise
    the default `emptyDir` manifest reports `files: false` and uploads or create-with-sources are 400
    (read-only `none` keeps 501 for create). `console.db` and `files/<session>/` blobs stay on the console's
    own `/state` PVC, not the shared claim. Without the human claim messages/human-file attach are 501; a
    project session still starts, but `project.md` does not reach the Pod (no refusal). Multi-node needs RWX;
    overlays and DB are single-node.
  - **Previews are narrow.** Inline preview is UTF-8 text/code and raster images only; HTML and SVG are source
    text; PDFs/Office are download-only. Preview cap `LIMES_MAX_PREVIEW_BYTES` (2 MiB); workspace downloads
    `max(256 MiB, LIMES_MAX_UPLOAD_BYTES)` (source/artifact downloads 512 MiB); diff read 16 MiB; tree 2000
    entries / depth 8 (skipping `.git`, `target`, `node_modules`, `_build`, `.mooncakes`, `__pycache__`,
    `.jj`, symlinks).
  - **Storage grows with sessions.** Seeds, snapshot blobs, the human channel, and the
    `sources`/`artifacts`/`human_files`/`projects`/`launches`/`console_audit` rows live in the state root and
    are **not pruned by retention** (only `ephemeral/`; upload staging is swept opportunistically when a new
    upload begins). `DELETE` removes containers/Pods and keeps files and DB rows. `outputs/` is snapshotted
    only when the artifacts list is read after stop or a file is pinned/declared — list/pin before
    `DELETE`/retention to keep a deliverable. Back up `console.db` (`.backup`/`VACUUM INTO`, or stop and copy
    DB + `-wal`/`-shm`), `files/`, `workspaces/`, `human/`, `sessions/` (K8s claims); no automated pruning; no
    human-file delete.
  - **Uploads go through the console.** No multipart parser or archive extraction: each file is one
    `POST /api/uploads` + one streamed `PUT` with per-file/per-session/count/TTL limits; human files reuse
    staging. Sources accept uploads, one Git repository (P1b) or a local folder snapshot via the local-only
    host bridge (P2); **P3** connectors, SSH remotes, PR creation, force push, a zip bundle, live project
    checkouts and multi-repo/GitHub App flows remain future.
  - **Single-person visibility and untrusted input.** The token holder reads every launch/audit row, project,
    Git source row, registry row, repo seed, source, human file, `project.md` and artifact; no per-file ACLs or
    share links. The console secret store is protected like the DB and audit ledger.
    Uploaded files, human files and cloned repos are untrusted model input (prompt injection, malicious
    scripts) — the same risk class as a model-run command, in a throwaway copy with no provider key; the
    declared manifest is data, never instructions.
  - **Host file facts, human files, repo seeds and Projects are host-owned; session records remain
    model-writable.** Metadata in `console.db` and snapshot bytes under `<home>/files/<session>/artifacts/`
    are outside the agent-writable session directory; the seed is mounted read-only at `/work` and
    `project.md` on the human channel is read-only to the agent. The Git token is a config-dir/container
    secret, never DB/sources/seed/agent env. Local socket: agent `/state` bind read-only. **K8s: the Pod
    mounts the whole `limes-session-records` claim read-write at `/state`** (and its own
    `workspaces/<session>` subPath read-only at `/work`), so on K8s the seed and other sessions on the
    claim are reachable writable through `/state`; the claim is a single-node storage boundary, not a
    per-session isolation boundary. Console-owned snapshot blobs stay on the console's own PVC (not seen
    by the Pod); human-file bytes on the human channel, read-only at `/human/files/…`. DB `0600`; the console re-validates every stored path (`sources/`, `artifacts/<id>/`,
    `human/files/`; normalized, no symlinks or traversal). Remains: `sessions/<id>/` (incl. `meta.json`,
    `exec.jsonl`, transcript) is still agent-writable, so those files are the host's word, not tamper-proof
    evidence. Human-file bytes live at `human/<session>/files/`, `project.md` at
    `<home>/human/<session>/project.md` (`<session>/project.md` on the claim), seeds at
    `workspaces/<session>/sources/`, snapshots at `files/<session>/artifacts/`.

  - **Evidence.** Console/UI tests + the container smoke cover this; tests are in [verification](verification.md);
    golden stays 43; no live Docker/Podman/K8s run is recorded (the Alma9/Kiri containerized
  console run is recorded under verification).

## Local host bridge (P2)

Since v0.20.0 ([ADR 0034](adr/0034-local-host-bridge.md)) the Linux and Windows host entries can start a
loopback bridge for **Open a folder…** and **Save to folder…**. Local-only, snapshot-not-sync, and the Windows
picker path is unproven live. Limits and boundaries:

- **Local-only.** Only `start`/`up` on a local host start a bridge. K8s, remote consoles and a hand-run `serve`
  without bridge env have `host_bridge: null`; no bridge manifest, Service, pod, volume or env on Kubernetes,
  and no native folder picker there. A Linux host without `zenity`/`kdialog` (or `LIMES_HOST_BRIDGE_PICKER`)
  gets a `503`; uploads/Git/Projects still work. `--listen` accepts `127.0.0.1` only (not `[::1]`); bridge
  limits are read by the bridge child: unset/blank → defaults, else integer `1..2147483647`
  (`0`/negative/non-integer → startup error naming it). `up`/`down`/`status` run on Windows/Kiri and macOS
  (Docker Desktop/OrbStack/Colima); on Linux they are the native `limes-console` entry. `bridge` is pure Node
  and cross-platform; a WSL-path `--state-dir` maps to `\\wsl.localhost\<distro>\...\host-bridge.json` for
  the Windows Node child (a missing distro is an error, never a silent `default`). The macOS bridge default
  picker is `osascript` (override still wins).
- **Snapshot, not sync.** A folder is copied in once (walk → summary → confirm → upload) and never mounted or
  watched; editing the folder afterwards does not change the session, and workspace edits do not flow back
  until the person saves. No mid-session source change, no live sync, no host bind mount.
- **No arbitrary path access.** The browser cannot name a folder; only the host-owned native picker creates an
  opaque grant (the bridge refuses `path`/`root`/`folder` fields); snapshot reads/save writes are scoped to
  it. A direct API caller holding the bridge token can still pick only through the host picker.
- **No secret-include override.** Secret patterns are always skipped in P2 (no "include secrets" flag or
  confirmation); skip rules are best-effort hygiene, not a guarantee a folder is clean — the person still
  chooses what to open. The skipped list is the first 200 entries in byte-sorted order; beyond that
  `truncated: true` with a `{path:"…", kind:"file", reason:"truncated"}` last entry. Export uses the person's
  selection, not skip rules; `..`, absolute paths, symlink targets/parents and (Windows/Node) `:`/drive
  prefixes are refused in write paths (snapshot reads allow `:` only for an exact manifest entry); missing
  parent dirs are created; non-ASCII `Content-Disposition` chars become `_`.
- **Changed-since-snapshot is narrow.** It compares a save destination with the baseline of a snapshot grant
  whose root **is that same destination folder** and that was picked in the same bridge session (the most
  recent matching snapshot); not a general comparison against arbitrary host files. Anything else existing is
  still an overwrite requiring confirmation; on Linux a changed-since-snapshot target is listed in both
  `overwrites` and `changed_since_snapshot`. Snapshot reads re-verify size/SHA-256 and return `409` on change
  (or when a manifest file was removed or replaced by a symlink); a changed file must be re-picked or removed.
- **No persisted grants or folder paths.** Grants are in memory (max 64, oldest evicted; a bridge restart drops
  them and the capability until the next `start`/`up`); no folder path, destination name, grant or token is
  stored in `console.db`, audit or logs. The `0600` `<home>/host-bridge.json` holds only
  `{pid,url,origins,started_at}`. Stopping the recorded pid is best-effort and has no command-line or pid-reuse
  check: Linux sends SIGTERM, waits briefly, then escalates to SIGKILL with a short wait; the state file is removed
  only when the process is gone, and if it survives SIGKILL the state file is kept with a warning naming the pid
  (a replacement bridge is not started over it; `down` still proceeds). The Windows Node entry has the same
  state-retention rule and escalates to SIGKILL where the platform supports it (`process.platform !== "win32"`).
  The bridge adds no migration and no audit action (`console.db`
  is schema v7 since ADR 0037 wave 4 [v6 audit detail since ADR 0036; v5 registries since ADR 0035]; its 25 audit actions are unchanged by P2):
  bridge export writes are host-side and **not** console audit rows (snapshot uploads use existing `attach`;
  artifact downloads `artifact_download`).
- **No zip/archive, no Git via the bridge, no model access.** No archive bundle or extraction, no Git clone/push
  through the bridge (Git stays console-side; `.git` is skipped in snapshots), no model tool, WIT import,
  prompt injection or model-visible folder path/secret list/destination. The bridge holds no provider or
  console token and never reads `console.db`.
- **Windows picker path unverified live.** The Node bridge protocol/walker and detached child are tested on
  Linux with a scripted picker, and the PowerShell `FolderBrowserDialog` command is unit-tested/injectable; no
  Windows CI runner or live desktop picker test is recorded.

- **Evidence.** `console/src` bridge tests, `console/core` config/redaction, `console/server` `/api/host`, Node
  `bridge.test.mjs`, Linux E2E (`tests/host_bridge_tests.sh`), container smoke (`host_bridge` non-null on
  start, `/health`, `0600` state, `down`; `null` otherwise) and UI js/wire; golden 43.

## Control-plane store and platform limits

- **The control-plane store is Phase 1 of ADR 0032 — one SQLite WAL database (`console.db`), with these
  limits.** Since 2026-12-21 ([ADR 0032](adr/0032-sqlite-wal-control-plane-store.md)) launches, `request_id`
  idempotency, quota/retention inputs, console audit and file-facts metadata live in `<home>/console.db`
  (schema **v7** since ADR 0037 wave 4; v6 audit detail since ADR 0036; **v5** since ADR 0035, adding the person registries; tables and migration detail in
  [console/README.md](../console/README.md#control-plane-store-consoledb)); old JSON/JSONL files are imported
  once and renamed `.imported`. Out of scope or unproven:
  - **Phase 1 only.** `session.db`/`usage.db` are not built (records and `audit/usage.jsonl` stay files); Postgres
    and multi-node/HA are Phase 3; K8s is single-node; one console replica (WAL is single-writer; two consoles
    must not share one DB).
  - **WAL needs a local POSIX filesystem.** No NFS/SMB or K8s RWX claim; `console.db` is on the console's own
    `limes-console-state` PVC (not the shared session-records claim). WAL is verified on open; refusal is a
    clear startup error, not a silent fallback.
  - **Windows/Kiri state root** must be a WSL ext4/Kiri volume, not a DrvFs bind mount (DrvFs/WAL unsupported and
    untested in Phase 1); a refusal leaves the console down until the person moves
    `--state-dir`/`LIMES_HOME`.
  - **Legacy import is one-time and forward-only.** `launches.jsonl`, `console-audit.jsonl` and
    `files/<session>/{sources,artifacts}.json` import on first open (torn/malformed skipped) and are renamed
    `.imported` best-effort; `legacy_imported` stops re-import; `.imported` files are inert clutter; a failed
    import returns the error and stays unmarked. No automatic down-migration: rollback restores a
    pre-migration backup (or removes the DB and renames `.imported` files back) with the old binary, which
    cannot read DB-only state.
  - **Backups are the person's job; the DB is not encrypted.** Use `.backup`/`VACUUM INTO`, or stop the console
    and copy `console.db` with `-wal`/`-shm`; copying only the DB while running can lose committed
    transactions. On K8s, back up the `limes-console-secrets` PVC together with `limes-console-state`; a DB
    restored without the secret store leaves `credential_health: missing`/`available: false` and leases and
    discovery fail clearly until the value files are restored. Deleting the K8s namespace/kustomization
    deletes both PVCs (DB, `files/` snapshots and secret values); hostPath session-records dirs survive.
    Backups are as sensitive as session records and the audit ledger; no per-user ACLs.
  - **No automated DB pruning or admin UI.** `launches`, `console_audit` and `control_events` are append-only
    (triggers reject `UPDATE`/`DELETE`) and grow with use; `DELETE` keeps DB rows and snapshot files,
    retention prunes only `ephemeral/`, and pruning is future work. Rejected/revoked tools keep rows and
    candidate artifacts; revoke is DB-first and removes the active directory through the derived sync (a
    persistently failing removal can leave a stale dir until a boundary/reconcile succeeds). No `limes-console db` inspect/backup command;
    use `sqlite3`. The source gate `scripts/check-console-security.sh` is static; it does not replace a
    runtime or cluster smoke.
  - **Audit failure-path coverage is partial; there is no browser Audit view.** Unknown-server and
    DB-read failures of MCP discovery are audited `mcp_server_update` false with `{name,source:"discover"}`;
    inline credential allocation/store failures audit `secret_set` false and the owner action false;
    unknown/invalid secret deletes are audited `secret_delete` false; `POST /api/providers/{name}/default`
    records `{"name","source":"default"}` (manual PUT has no source); a session provider override records
    `{"provider":"<name>"|null}` with the session id; skill enable/disable records `skill_update`
    `{"name","enabled"}` (25 actions total). Still missing: some post-mutation re-read failures (for
    example a provider/MCP view read failing after the write succeeded) and an explicit audit when the
    secret value-file unlink fails after the metadata row was deleted (the delete reports success and
    logs a warning; the orphan file is not tracked). `GET,HEAD /api/audit` is the read entry; filters,
    pagination beyond the `before` cursor and a browser view are follow-up UI work.
  - **Proposals does not poll toolhost while idle.** Opening, the in-view **Refresh** button and a
    successful action refresh `GET /api/toolhost` before the list (an open waits for an in-flight
    toolhost refresh), so `served` updates on every person action; a toolhost change made externally while
    Proposals sits idle is reflected on the next Refresh/reopen.
  - **Catalogs, secret values, config, keys, Git token and byte stores stay files.** `config.json`, the
    console **secret store** (`<secrets_dir>/<sec_…>`; local `/config/secrets`), `git.token`/
    `LIMES_GIT_TOKEN[_FILE]`, derived MCP catalogs, `<home>/tools/` bytes and imported `<home>/skills/` bytes
    are not DB rows; registry metadata and secret metadata (fingerprint only) are (v7). The secret store is
    owned solely by `console/durable/secrets.mbt` (wave 5: sole production reader/writer; writes only from
    the person-authenticated registry API, reads via core's `SecretReadPort`/discovery), and tool
    candidate bytes are authoritative artifact bytes written by `console/durable/tools.mbt` at explicit validated boundaries, while the `active/` dirs are a derived outbox-backed projection (`sync_tool_active`, wave 6: synced from DB active tools + candidates at activation/revoke/startup/reconcile; the toolhost reads `active/` read-only; last-good preserved on per-tool failure; a stale revoked dir can persist if removal keeps failing). No secret value,
    provider key or Git token enters `console.db`; the Git token never enters sources, launch records, logs,
    argv or session env. The DB and secret store must be backed up and protected together: a DB restored
    without the store leaves providers/MCP servers without credentials, which the APIs/UI now report
    (`credential_health` / `available=false` / `problem`) and lease and discovery calls refuse through the
    shared core secret read validation (`SecretReadPort`; file I/O in `console/durable/secrets.mbt`; id shape,
    no symlink, regular file). There is no DB
    encryption. A metadata row is not deleted automatically when its value file disappears; deleting the
    secret or fixing/restoring the file is a person action.
  - **Schema migration to v7.** `user_version = 2` added `human_files` and `artifacts.from = 'declared'`;
    `user_version = 3` added `sources.url/ref/commit`, `file_sessions.mode='repo'` and `projects`;
    `user_version = 4` added `tools`/`tool_builds`/`capability_grants`/append-only `control_events` (the four
    start empty); `user_version = 5` (ADR 0035) adds `providers`, `provider_sessions`, `mcp_servers`,
    `mcp_server_sessions`, `skills`, `secrets` (metadata only) and `toolhost`, all empty; `user_version = 6`
    (ADR 0036) adds `console_audit.detail` (`TEXT NOT NULL DEFAULT ''`; existing rows read `''`) and the
    authenticated read API `GET,HEAD /api/audit` (newest first, `limit` default 100/max 500, exclusive
    `before` seq cursor, detail JSON projected as `{}` for legacy/malformed rows); `user_version = 7`
    (ADR 0037 Phase 4a/4b) adds the transactional `outbox` table and its `(status, id)` index
    (existing tables/rows/triggers untouched; outbox starts empty; rows are never deleted/pruned yet) and
    the `GET,HEAD /api/outbox` / `POST /api/outbox/reconcile` routes; wave 6 adds the second action value
    `sync_tool_active` with **no table/index/migration change** (schema stays v7; an older wave-5 v7
    console treats it as an unknown action failed fact and does not maintain active dirs). There is **no import
    from the removed v4 file registries** (rapid-iteration decision): old `LIMES_PROVIDER_*`/`LIMES_MCP_*`
    files and `provider.key` are ignored/deleted, and providers/MCP servers must be re-added in the console.
    The v5 tables are the v4 set plus the seven registry tables; v6 adds the audit-detail column only; v7
    adds the outbox table/index only. v1–v6 migrate on open with rows preserved (imported sources get `NULL`
    Git columns); a fresh DB ends at v7; migration is forward-only and an older console refuses a newer DB
    (keep a pre-upgrade backup). The importer is unchanged (only `outputs`/`pinned`; never invents
    `declared`); the golden contract keeps its legacy columns. `human_files` rows and human-channel bytes
    back up together; `projects`/Git/tool/registry/outbox rows, repo seeds, `project.md`, snapshots, human
    files, `tools/`, `skills/`, the secret store and remote branches are separate pieces (remote branch,
    `git.token` and the secret store are not in DB backups; outbox rows are in `console.db`, no separate
    backup item). The audit read API has no browser view or filter UI yet (read via `GET /api/audit`/SQLite);
    audit target detail never contains secret values. There is no outbox pruning/retention or outbox UI yet
    (API facts, startup explicit boundary + warning only); `done` outbox rows accumulate.
  - **Community SQLite client, SQLite adapter package.** `console/db` uses `moonbit-community/sqlite3@0.2.5` (Apache-2.0;
    SQLite **3.49.1**; native+wasm; `moonbitlang/async` 0.22.7→0.22.11), statically linked, allow-listed for
    `.imported`; eight console packages, twenty tracked interfaces; no C files or hand-written bindings; `ffi.mbt` has two
    libc externs (`chmod` for `0600` DB, no-op on Windows; `rename` for `.imported`). Tradeoffs (3.49.1 vs the
    removed 3.55.0 amalgamation/`native.c`/`LICENSE.sqlite`, 10.5 MB / 291,588 lines; dropped
    `SQLITE_DQS=0`/`SQLITE_OMIT_LOAD_EXTENSION`; the static-link `libffi.a(sqlite3.o): unixDlOpen…` warning
    plus MoonBit core `statx`/`getaddrinfo` warnings) are in
    [ADR 0032](adr/0032-sqlite-wal-control-plane-store.md); the static musl link was 8,702,400 bytes at v0.20.0
    (`not a dynamic executable`). `just moon-console-musl` and console images must keep building; future
    migrations are forward-only.
  - **Storage layers: Phase 1 + Phase 2 read model/Phase 2a file-store slice + Phase 3 repository layer
    and core filesystem closure, with explicit remaining debt ([ADR 0037](adr/0037-durable-and-sqlite-layers.md)).**
    `console/core`
    production code imports no `console/db` and does no filesystem I/O (`@fs` is test-only in core); core keeps
    policy/validation/records and three composition-installed ports (`ConsoleAuditSink`, `McpCatalogSink`,
    `SecretReadPort`). `console/repo` owns control-plane persistence and domain records, so
    `console/server`/`console/launcher` have **0** direct `@db` references (was 131/28) and `@db` appears only in
    `console/db` and `console/repo`. The layer gate `scripts/check-console-layers.sh` (7 `ok` lines, **94**
    production files / 8 manifests; wave 5 net −1: launcher loses `secrets.mbt`/`tools.mbt`, durable gains
    `tools.mbt`) enforces this with 0/0 ceilings, keeps core and durable off both, and adds core's no-`@fs`
    rule; the security gate scans both `@fs.` and `@afs.` writes and allows durable writes only in
    `console/durable/{retention,mcp_catalog,secrets,tools}.mbt`.
    **`console/durable` owns the file adapters and read model but not all of the main file store:** it projects
    the host journal/checkpoint/transcript (hash chain, summary, unknown starts, waits, checkpoint
    `verified`/`stale`/`missing`/`invalid`, warnings) behind `GET /api/sessions/{id}/journal`; it runs the
    moved retention sweep (`ephemeral/` only), the usage-ledger read (core keeps the pure sum), the derived
    MCP catalog writes (behind core's port, `<home>/mcp` only), the **full console secret store**
    (`secrets.mbt`: read/health plus wave-5 write/delete; `console/launcher/secrets.mbt` is deleted; durable
    is the sole production secret-value reader/writer — writes only from the person-authenticated registry
    API, reads only through core's `SecretReadPort`/discovery; no value in DB/audit/logs/argv/catalog/errors)
    and the **tool artifact store** (`tools.mbt`: manifest validation + candidates/active, moved from
    `console/launcher/tools.mbt`; host-owned derived files written only at explicit validated
    proposal/activation/revoke boundaries; the model cannot write the store; the toolhost reads `active/`
    read-only; at wave 5 active dirs were not outbox-backed — **wave 6 adds the `sync_tool_active` projection** below; manifest validation living with the durable store
    rather than core is target-placement debt). It does not write or repair the journal/checkpoint, project
    the gateway usage ledger or toolhost idempotency state into the read model, and has no browser UI
    (API-only). **Remaining main file store — Phase 2 is not complete:** uploads, sources, workspaces,
    snapshot blobs, the declared `outputs/artifacts.json` manifest reader (`files.mbt`/`artifact_manifest.mbt`),
    human files (`human_files.mbt`), Git seeds/projects/push (`git.mbt`) and skill bytes (`skills.mbt`) still
    live in `console/launcher`, as does runtime/toolhost lifecycle. The target repository/runtime/durable
    ports for the remaining file/store operations and the Postgres seam are retained Phase 3 debt/ADR 0032.
    Console continuation passes `--resume` and the host builds the
    factual briefing; K8s/local legacy continuation is unsupported. **Phase 4 first vertical slice
    (2026-12-27, wave 4; wave 6 below adds the second projection `sync_tool_active` and DB-first revoke):** schema **v7** adds the transactional `outbox` table and an explicit,
    person-triggered reconciler for **derived MCP catalog projections**. One `refresh_mcp_catalogs` row
    is enqueued in the same SQLite transaction as each of the six MCP/tool/toolhost mutations; upserts,
    allowlist re-sets and toolhost saves enqueue conservatively even when stored values are unchanged
    (materialization is idempotent; deleted-catalog repair relies on the row), a missing delete or
    rolled-back transaction enqueues nothing, and a failed server request can leave a pending row from an
    intermediate write (resolved at the next boundary). Explicit boundaries materialize the catalogs when
    the effective signature changed **or** an open row exists (an enqueued row always forces an actual
    idempotent write, repairing deleted/stale catalogs); `GET,HEAD /api/outbox` exposes the facts and
    `POST /api/outbox/reconcile` drains a bounded open batch, materializes the catalogs once per batch and
    marks rows done/failed with bounded factual `last_error` (unknown actions are marked failed with a
    factual message and remain failed for later passes; `200` facts even when rows failed; only
    outbox-table read/mark/summary errors are `500` — an effective-control/registry load failure, catalog
    write failure or unknown action is a failed fact with `200`; idempotent for the produced action). The
    global and per-session catalog writes are both attempted and joined, so a partial failure can leave one
    new file: catalogs are non-authoritative and there is no atomic rollback across catalog files; the
    signature stays old and rows stay failed until the next explicit boundary or person reconcile repairs
    them. Rows are never pruned yet. Startup is an existing explicit boundary: it materializes the catalogs
    and may resolve open refresh rows (a failed row becomes failed; a later startup with the blocker gone
    marks it done), then warns when pending+failed > 0; there is no background loop, no automatic reconciler
    and no UI panel. **At wave 4 only MCP catalog projections were outbox-backed:** other cross-store writes (file
    seeds/uploads/workspaces/snapshot blobs, human files, Git seeds, skills staging/index, and the
    durable-owned tool artifact/candidate/active directories) still use explicit-boundary materialization + rollback-on-known-
    error without outbox rows, so a crash between such a DB row and a derived file can still leave it
    missing/stale until the next explicit boundary; pre-existing cross-store rollback gaps outside the
    catalog projection (e.g. toolhost start/stop acts before persisting the row) remained; wave 6 replaces the old
    "remove active dir before DB revoke" gap with DB-first + visible pending repair (stale-dir residual risk
    remains). Nothing
    auto-adopts, auto-repairs, auto-resumes or auto-retries a projection, task, tool or LLM call, and
    `unknown` stays unknown; startup/explicit boundaries and the person-triggered reconciler retry only the
    idempotent host-owned catalog/active-dir writes, never a task/tool/LLM/session call. A stale checkpoint or
    unknown start is reported as a fact, never a retry signal. Catalog writes, active-dir sync and retention are
    explicit-boundary durable maintenance (catalogs/active dirs also driven by open outbox rows and the person-triggered
    reconciler), not policy/advice/automatic retry. At wave 4 the console enqueued only
    `refresh_mcp_catalogs` with target `mcp/catalogs`; **wave 6 adds `sync_tool_active` with target `tools/active`**;
    arbitrary/unknown action rows exist only as manually
    seeded DB rows/tests. The handler key is the action only (`target`/`fact_kind` are not part of it), and
    there is no head-of-line guarantee for manually seeded unknown action rows. `session.db`/`usage.db`
    (ADR 0032 Phase 2) and Postgres (Phase 3) remain separate. A backup set adds `<home>/tools/state/` with
    `tools/` and needs no separate outbox item (`outbox` rows live in `console.db`; derived catalogs and active dirs
    regenerate at the next boundary or reconcile); the read model adds no backup item
    (journal/checkpoint/transcript are the existing `sessions/<id>/` files); restore is a person action and
    never auto-runs reconcile, adopt or resume.
    **Phase 4b — tool active-directory outbox + DB-first revoke (2026-12-28, wave 6):** the second outbox-backed
    projection is `<home>/tools/active/` (`sync_tool_active`, target `tools/active`; schema stays **v7**, no
    table/index/migration change; new constants in `console/db` and `console/repo`). `activate_tool` and
    `revoke_tool` enqueue **two rows each in one transaction** — `refresh_mcp_catalogs` first (lower id), then
    `sync_tool_active`, same `created_at`/reason; failure of either insert rolls the tool/grant/revocation and
    both rows back; the other four mutations enqueue one refresh row. `console/durable/tools.mbt` adds
    `read_tool_candidate_artifact` (validated candidate read used by operator grant instead of a server `@fs`
    reader) and `sync_active_tools` (full idempotent sync from DB active tools + candidates: validate
    names and duplicate names/ids up front (tool-id format is checked when its candidate is read); remove non-desired entries including stale/orphan/hidden `.tmp-*`/`.old-*`,
    unlinking symlinks without following; materialize desired tools atomically `0755`/`0644`, requiring the
    candidate manifest `name` to equal the desired active name (mismatch is a per-tool error with last-good
    preserved and others proceeding); join per-tool failures; preserve last-good active dirs; refuse
    symlinked/non-directory roots; empty specs create no dirs; no candidate deletion). Server
    `mcp_registry.mbt` adds `load_active_tool_specs`/`sync_tool_active_dirs`/`refresh_tool_active_dirs` and the
    package-level process-local `@async.Mutex` `tool_active_lock`; `tool_control.mbt` runs grant, auto
    activation and revoke in locked critical sections, with the lock acquired **before** the pending/live
    status check and held through candidate read/pre-materialize, DB commit and active-dir sync + marks (a
    concurrent second grant gets one `200`/one `409`; a stale snapshot cannot re-materialize a revoked tool
    or mark newer rows done; failed activation rolls back from the DB active set — pending orphan removed,
    other active tools preserved — never blind remove-by-name). It syncs after committed
    activation/auto-activation and revokes
    **DB-first** (DB failure leaves the dir untouched/500; committed revoke with sync failure returns 200, DB
    revoked, catalog removes the tool when its refresh succeeds, failed `sync_tool_active` row retried later; old pre-DB
    `remove_active_tool` gone); the `sync_tool_active` reconciler branch loads active tools, syncs and marks only
    the group's ids under the same lock; load/sync failure is a `200` failed fact, only outbox-table errors are `500`, both actions
    at most once per batch; startup runs `refresh_tool_active_dirs` (self-locking) **before** the existing lazy
    toolhost-start/refresh check (so DB-active dirs are repaired and orphans removed before the "nonempty"
    check; existing lazy rule may then start the managed toolhost; sync itself never starts/stops; a failed
    startup sync does not block the lazy rule), then
    provider reload, catalog refresh and warning; warning text ends `retries host-owned projection writes (MCP
    catalogs, tool active dirs)`. Freehand: DB active rows decide the desired set; candidates authority;
    active dirs derived/non-authoritative/outbox-backed; last-good preserved; missing candidate failed fact;
    no secret/argv; model can't write the store; no auto-enable/grant/capture; person-triggered reconcile only;
    no background loop. **Compatibility:** an older wave-5 v7 console treats `sync_tool_active` as an unknown
    action failed fact and does not maintain active dirs (no data loss; keep the pre-upgrade backup).
    **Honest gaps / residuals:** other cross-store projections still have no outbox row (uploads/sources/workspaces/
    snapshot blobs, human files, Git seeds, skills bytes/enable state) and the remaining main file store stays
    in `console/launcher` (Phase 2 not complete); tool manifest validation sits in durable rather than core;
    the pre-existing toolhost start/stop-before-row gap remains; a persistently failing revoked active-dir
    removal can leave a stale dir a hot-reloading toolhost may still serve until a boundary/reconcile succeeds
    (catalog no longer advertises it; failed fact visible); last-good active bytes can still be served while a
    candidate read fails; `lstat` non-not-found errors are treated as `Unknown`/absent (host-FS EACCES/EIO edge;
    a sync could mark done with inaccessible remnants); a failed startup sync does not block the lazy rule;
    candidate read is lstat-then-read (TOCTOU); the toolhost scans hidden/symlinked entries (pre-existing); the
    lock is process-local only (one console process per home; no cross-process lock); outbox rows are never pruned, no outbox UI, no
    background/automatic reconciler, no journal UI, `session.db`/`usage.db`, Postgres seam or K8s toolhost
    lifecycle/skill delivery yet. Tests/counts: db 58, repo 3, durable 42, server 104; console 560, native 622,
    MoonBit total 849; shell 1931/Node 151 unchanged; production files 94; layer gate 7 `ok`/94/8; security
    gate 6 ok/94.

- **Outbox/reconciler Freehand check (ADR 0037 Phase 4a/4b).** *Model/person:* the model
  decides the task and calls tools; the person inspects row facts and triggers `POST
  /api/outbox/reconcile`; the gateway lease/policy stays authoritative for what any session may call.
  *Environment:* the outbox is host-owned storage maintenance only — the reconciler writes the derived MCP
  catalogs and syncs the derived tool active directories (idempotent projections, never authority; DB active
  rows decide the desired set; candidates are authority for artifact bytes) and never changes DB facts (MCP servers, allowlists,
  tools, grants, toolhost rows, secrets), enablement, policy, sessions or launches, never starts/stops a toolhost,
  never reads the host journal/checkpoint, and never retries a task, tool call, LLM request or session.
  There is no background loop, automatic reconciler or UI panel; startup is an explicit boundary
  that syncs the active dirs (before the existing lazy toolhost rule), materializes the idempotent catalogs and may resolve open rows, then warns when
  pending+failed > 0; a failed startup sync does not block the lazy rule. Active-dir mutations/syncs serialize on the
  process-local `tool_active_lock` (one console process per home; no cross-process lock), acquired before the status
  check: a concurrent second grant gets `409`, a stale snapshot cannot undo a newer commit, and a failed DB
  activation rolls back from the DB active set (not blind remove-by-name). Revoke is DB-first; last-good active dirs are
  preserved on per-tool failure and missing/invalid candidates are failed facts (a candidate manifest `name` must
  match the desired active name); a persistently failing revoked-dir removal is a stale-dir
  residual risk (catalog no longer advertises it; failed fact visible); last-good bytes can still be served while a
  candidate read fails; `lstat` non-not-found errors are treated as `Unknown`/absent (EACCES/EIO edge); candidate
  read is lstat-then-read (TOCTOU); the toolhost scans hidden/symlinked entries (pre-existing). *Facts vs policy:* `pending`/`failed`/`done`, `attempts`, `served` and bounded `last_error` are
  facts, with no advice, ranking, auto-resolution or retry classification; the startup warning is factual.
  `last_error` is bounded factual text (≤1000 code units) with no secret/credential/value/argv; it may name
  the failed catalog/active/candidate path and is visible only through the person-token API and the console log. *What the
  model can see:* no outbox row or `last_error` is exposed through a model route, prompt, tool, capability
  or catalog; the outbox API is person-token only and adds no new mount; the model cannot write the tool
  store or edit grants and gets no new route/prompt/tool/capability. Locally the agent gets `<home>`
  read-only at `/state`; `console.db` is `0600` on that bind, so its readability follows the existing
  uid/permissions and mount boundary (ADR 0032), not an outbox-specific gate. Secret values never appear.
  *Honest gaps:* other cross-store projections have no outbox row yet, the pre-existing
  toolhost start/stop-before-row gap remains, a persistently failing revoke dir removal leaves a stale-dir
  residual risk, outbox pruning/retention, a UI and a background/automatic
  reconciler remain debt (above).
- **Secret-store and tool-artifact Freehand check (ADR 0037 wave 5 / Phase 2a).** *Model/person:* the person
  creates/rotates/deletes credentials in **Secrets** or the provider/MCP forms (explicit person action); the
  model can propose a tool only through `limes_control`/`tool.propose`, and capability grants stay with the
  person. *Environment:* `console/durable/secrets.mbt` is the only production secret-value reader/writer
  (person-authenticated registry writes; core `SecretReadPort` reads for gateway leases and person-triggered
  discovery) and `console/durable/tools.mbt` writes tool candidates/active only at explicit validated
  proposal/activation/revoke/startup-sync/reconciler boundaries (wave 6 adds validated candidate read and
  `sync_active_tools`; active dirs are now the outbox-backed `sync_tool_active` projection; DB active rows
  decide the desired set, candidates are authority and the candidate manifest `name` must match the desired
  active name, last-good dirs preserved on per-tool failure; active-dir work serializes on the process-local
  `tool_active_lock`, and failed activation rolls back from the DB active set); no
  auto-capture, no auto-grant/activation change and no new model
  route, prompt or capability. *Facts vs policy:* validation/digest/size/symlink checks and secret-file
  health are facts; capability policy and grants stay in server/core; manifest/digest errors are factual.
  *What the model can see:* no secret value in errors/logs/DB/audit/catalogs; the stable missing/
  invalid-id/symlink/non-regular/no-dir errors omit the secret-file path (some underlying `x/fs`
  errors may include the operation path and directory-setup errors quote `<secrets_dir>`), no
  candidate/active store write path, no new mount; the toolhost reads `active/` read-only and never the DB; the local
  `<home>` read-only `/state` caveat for `console.db` is unchanged. *Honest gaps:* the remaining main file
  store is still in `console/launcher` (Phase 2 not complete); tool manifest validation sits in durable
  rather than core; a persistently failing revoke active-dir removal can leave a stale dir a
  hot-reloading toolhost may still serve until a boundary/reconcile succeeds; the pre-existing toolhost
  start/stop-before-row gap remains; no auto-repair/retry/adopt.
- **Kiri is root-equivalent, and its boundary is not made strong by `--user`.** Kiri wraps a runtime with
  root-level host authority, so a Kiri "container" is not a strong security boundary: its agents are
  downweighted, not trusted. Kiri 0.3.3 on AlmaLinux 9.9 was exercised with `kiri version`,
  `kiri info`/`engine status`, `kiri image inspect` and `kiri run -d --user <spec>` (`1000:1000` and `0:0`
  both run as that uid); the profile is Docker-shaped and gets no `--userns=keep-id`. On Linux a non-root console
  container also gets the socket's numeric group and group `0` (Kiri's bind-mounted socket appears `root:root`
  `0660`); a root bootstrap gets neither. `--user` picks the container uid, not isolation; the socket launcher
  keeps the same rule for `kiri` (its `docker`/`podman` profiles are generalized and not Kiri).
  A live Alma9/Kiri 0.3.3 run of the containerized console (`setup`/`start`/session/down, root
  bootstrap) is recorded in [verification](verification.md#real-runtime-evidence-not-part-of-just-check); Windows/Kiri
  WSL, rootless/rootful Podman and the other profiles remain live-unverified.
- **macOS is served by the Node launcher, not a native console build, and has no live run in this tree.**
  `tools/limes-launcher up/down/status` supports Docker Desktop, OrbStack and Colima: the console state is a
  named Docker volume (`limes-console-state` → `/state`; SQLite WAL stays on the VM filesystem, never a host
  VirtioFS bind), the config dir (`~/.config/limes`) and secrets stay host binds, the console runs as `0:0`
  with `GroupAdd: ["0"]` while session containers run as `LIMES_LAUNCHER_USER` (default `1000:1000`), Node talks
  to the host engine socket while the console binds the VM-side `/var/run/docker.sock`, and the picker is
  `osascript`/`open`. Offline tests cover the Unix-socket transport, detection order, volume/create-body shape,
  config/secrets modes and picker/browser injection; **live macOS checks are still required** for the socket
  bind, volume `Mountpoint`, root chown on the volume, WAL on the volume, osascript, `open` and Docker Desktop
  Enhanced Container Isolation (which may block socket mounts unless the image is allowlisted). Podman machine
  is not supported (dynamic socket, non-`/var/run/docker.sock` daemon bind). Published `limes:dev`/console/
  toolhost images are built on the CI runner architecture (amd64); Apple Silicon needs Rosetta emulation or
  locally built arm64 images (only the console image has a native arm64 build path here). The host `limes`
  CLI (sessions/`watch`) reads files under the host `$LIMES_HOME`, so it does not see console sessions whose
  state lives in the macOS Docker volume; use the console UI/API (or export/backup the volume) there.
- **Windows/Kiri launch is Node-only, with no live Windows/WSL runner in this tree.** (The Linux
  Kiri path on Alma9 is exercised live; it does not exercise the Node `up`/`down` entry or WSL.) `up`/`down`/`status`
  forward the same console env knobs as Linux `start`, default the state to `<WSL home>/.limes`, refuse DrvFs
  state dirs and unsafe roots, `chmod 700` the WSL secrets dir, probe both images before creating anything, and
  stop a bridge before Docker on `down`; `bridgeStateFileFor` refuses a WSL path without a distro. Real
  PowerShell `FolderBrowserDialog`, `cmd.exe` custom-picker quoting, WSL socket/`GroupAdd`/uid-1000 ownership,
  `\\wsl.localhost` writes, Kiri restart policy and a real Windows Node run remain live-unverified; POSIX
  `0600`/`0700` are not enforced on Windows/DrvFs (protect the config dir with Windows ACLs). Native Windows
  console builds (`.cmd`/`.bat`, legacy `local`) remain unsupported/untested.
- **Windows native console and `.cmd`/`.bat` runtime handling are untested.** Branches are implemented from the
  plan: `%USERPROFILE%`/`%APPDATA%` resolution, drive-letter and case-insensitive containment,
  `cmd.exe /C start` browser opening, console control events in the shutdown shim, and `.exe`/`.cmd`/`.bat`
  runtime commands. Pure tests cover path rules and command selection; process spawning, Windows user/keep-id
  differences, `host.pid`/SIGUSR1 stop and a real Windows build/run have only been exercised on Linux. POSIX
  `0600`/`0700` are not enforced on Windows; protect the config dir with Windows ACLs. Build and smoke on
  Windows before claiming support.
- **Provider-key and user mapping on rootless Podman/non-1000 hosts is not proven.** Docker and Kiri launch the
  agent as `LIMES_LAUNCHER_USER` (default `1000:1000`); rootless Podman adds `--userns=keep-id` to the console,
  agent and gateway, while rootful Podman (root bootstrap) omits keep-id and runs the agent as
  `LIMES_LAUNCHER_USER` with the root chown rules. The home (`/state`), session state dir and `/human` are host
  binds, so console host uid, container user and file ownership must agree. Root bootstrap runs the console
  container as `0:0` and chowns `sessions/<id>`/`ephemeral/<id>` to `LIMES_LAUNCHER_USER`, and the audit dir
  (plus an existing regular ledger) to image user `1000:1000`; non-root runs it as host uid:gid with the socket
  group on Docker, the socket group plus group `0` on Kiri (its bind-mounted socket appears `root:root` `0660`),
  and `keep-id` on rootless Podman, and does not chown; a failed chown fails the start. Choosing keep-id from the
  bootstrap user (not from probing the daemon) means a non-root bootstrap against a rootful Podman daemon passes
  keep-id to a daemon that rejects it; use the root bootstrap or explicit user/socket setup there.
  Local `setup`/`start` no longer read or write `provider.key`: the config dir holds `config.json`, the
  console-owned `secrets/` store (mounted read-write at `/config/secrets` in the console container only) and
  optional `git.token`; the local gateway leases provider/MCP credentials from the console. Only the gateway
  gets a lease or key (legacy console-less launches by env; K8s by Secret reference, inlined into the Pod
  spec with `LIMES_PROVIDER_KEY_FILE`, or console provider lease). On K8s the console secret store is the
  `limes-console-secrets` PVC (`/config/secrets`); its init container needs permission to run as root with
  `CHOWN`/`FOWNER`/`DAC_OVERRIDE`, which restricted Pod Security policies may forbid (then pre-own the volume
  or relax the namespace policy); this path is not live-verified on a cluster yet. Rootless Podman `keep-id` (agent
  and gateway), a non-1000 host user and the Linux bootstrap's root/non-root paths remain live-unverified (unit tests
  assert argv, `UsernsMode`, groups, ownership); a mismatch shows as permission errors on the session record, human
  inbox or P1a human-file path.
- **The 43-case contract harness runs against golden transcripts, not a live oracle, and is not a proof — nor a
  coverage target.** The Rust console it came from was a prototype, not a specification: oracle transcripts
  pin prototype behaviour, so the store is a *drift detector* (a changed status/body/file/runtime invocation
  shows as a diff), not a checklist; a missing golden case is not a hole. The harness compares the MoonBit
  binary with `console/tests/golden/` — all 43 candidate-recorded as of ADR 0035 (the 18 originally
oracle-captured and 25 candidate-recorded cases; 22 re-recorded on
  2026-12-21 for `console.db`) (`just moon-console-golden` / `console/tests/run.sh --golden`).
  Candidate-recorded goldens are contract snapshots, not parity evidence; the manifest records `recordedFrom`,
  recording is explicit (`--record-golden --case/--group`) and diff-reviewed
  ([ADR 0024](adr/0024-candidate-recorded-goldens.md)). Oracle modes (`--oracle-bin`, `--oracle-only`,
  `--write-golden`) remain for external binaries; runtime-protocol differences are advisory unless
  `--strict-runtime-protocol`. It runs real binaries over loopback with fake runtimes; Unix-only cases skip;
  CI/release run it and the loopback smoke, not `just check`.

- **The session layout has two first-party readers.** Rust `limes-session` serves the terminal door and
  `limes watch`; MoonBit `console/session` serves the console; `crates/host/src/sessions.rs` is the host's
  writer-side parser for the lock, `meta.json` and the session list. All three parse the same small layout, so
  a new field must be added in all and every suite must pass (golden harness + shared fixtures are the
  conformance gate); unifying the CLI and console on one reader is future work, not a silent rewrite.
- **Timeline `seq` is a list index, not a stable id.** The transcript comes first, then `exec.jsonl`
  sorted by time, then the task ledger; a row appended to an earlier source shifts the `seq` of later rows.
  `limes watch` now reconciles by row content (printing the changed suffix, so an insertion may repeat a
  moved row but never loses the tail), and the console UI already detects renumbering and re-reads the full
  timeline. Stable server-assigned ids remain the real fix and a follow-up; `GET /api/sessions/{id}/events?since=`
  keeps the index-based cursor contract.

## Session records, evidence and gateway

- **Provider context-overflow recovery is a bounded request, not a memory rewrite.** On a
  provider `context-overflow` the loop retries once with system + the most recent 8 messages
  and a factual note; the transcript file is unchanged (all messages plus the note are kept).
  If that bounded request also overflows (for example a single huge recent message), the run
  fails with the typed error after 7 requests; there is no third attempt and no memory
  deletion, so the model must edit its transcript to shrink it before a later run. There is no
  proactive/threshold compaction and no automatic summariser.
- **The transcript has two names, and the old one is a symlink.** It lives in `<session>/memory/transcript.json`
  (mounted into the sandbox); `<session>/transcript.json` is a relative symlink written at run start for older
  readers or `cat`. A directory copied *without* preserving symlinks leaves both as regular files; the next
  run keeps `memory/` — the copy `$LIMES_TRANSCRIPT` and `memory.write` name — and a differing old copy is
  preserved as `transcript.json.pre-memory` rather than deleted (an identical one is dropped). Nothing reads
  that backup: it is for a person to recover from, not display.
- **The exec record is the host's word, not a proof against the model.** Every command the host starts is a
  hash-chained line in `<session>/exec.jsonl`, so a person sees what ran instead of what the model says, and
  an edit breaks the chain where it happened. But the file lives in the session directory, which must be
  writable (the transcript is there), and host and model commands share one container and uid: a model that
  deliberately rewrites the record can. It catches accidents and after-the-fact edits, not a hostile model.
  That needs the executor outside the sandbox — [ADR 0004](adr/0004-execution-boundary.md)'s second boundary,
  decided as [ADR 0009](adr/0009-execution-sandbox-split.md) and implemented by the provider client. Once a
  provider runs with the session directory unmounted (gate G1/G3), a model command loses write access; the
  record is still the host's word, not proof a command did only that.
- **The audit chain proves the ledger was not edited after the fact, and nothing more.** Each line carries
  `prev`/`hash`, so a changed digit or deleted line is reported where it happened; `limes-audit seal` catches
  the tail truncation a chain cannot. It does not prove nothing was *left out*: a gateway that never wrote a
  line leaves a valid chain, and a modified gateway could write a valid-looking one. Attribution is still "the
  model did it" — the ledger records the gateway's configured owner label, not a
  per-command identity. The transcript remains the model's draft, not evidence.
- **The runtime has no per-command egress policy.** The credential is outside it (see
  [the gateway](operations.md#the-credential-gateway)), but the network is not: a command can reach the
  internet. `unshare -n` is denied inside the container, so closing this needs a per-command namespace we
  cannot create or a microVM platform that provides one. On Kubernetes the opt-in first step is
  `deploy/networkpolicy.yaml`, a Pod-level step a person applies; enforcement is the CNI's (`kind`'s default
  does not enforce one) and untested on a cluster that enforces one.
  [ADR 0009](adr/0009-execution-sandbox-split.md) keeps this **open by default** even after the split: only
  the credential was the leak, a separated sandbox cannot reach the gateway structurally, and a deny-all tier
  would break package installs, fetching and networked MCP.
- **Networked MCP breaks once the sandbox is separated — deferred until the broker.** *Deferred (M4).* Today
  `limes-mcp call` reaches the gateway's `/mcp/...` route because the command shares the agent's network
  namespace. After ADR 0009 that route is structurally gone, so MCP needs a broker in the agent container (or
  its own service) with its own authorization and metering. Until then a sandboxed deployment has no networked
  MCP — a documented regression, not a silent one.
- **KubeSolo and Swarm are not supported deployment targets.** *Deferred, not planned.*
  [ADR 0009](adr/0009-execution-sandbox-split.md) §8 records why: KubeSolo's default CNI does not enforce
  NetworkPolicy, it has no scheduler or RuntimeClass, and Swarm gives no Pod, NetworkPolicy or RuntimeClass
  for more engineering than Compose. Multi-host is K3s. A deployment needing either reopens the question with
  its constraints.
- **The gateway's TLS is not self-contained, so its binary must match the target.** On Linux the TLS client
  calls `dlopen("libssl.so.3")` at the first `https://` request; a static glibc gateway could only load an
  OpenSSL built against the same glibc, and a mismatch crashed in the loader (SIGFPE on AlmaLinux 9 with a
  Debian 12 build; SIGSEGV in Alpine). The build is now two dynamically linked artifacts — glibc for
  host/tests, musl for Alpine (`libssl3` installed) — and `gateway/tests/tls_smoke.sh` covers the TLS leg
  offline. Remaining constraints: the host artifact must be built on a glibc no newer than the target's; the
  musl artifact runs only in the musl image;
  [gateway/README.md](../gateway/README.md) has root cause and per-target guidance. Host HTTPS and image
  smokes were verified; a real model provider was not.
- **Locally launched sessions share one ledger file by default.** The local console mounts the audit file's
  directory at `/audit` into each session's gateway, so every local launch appends to
  `<home>/audit/usage.jsonl`; on the containerized path `start` fixes
  `LIMES_AUDIT_FILE=/state/audit/usage.jsonl` (a host `LIMES_AUDIT_FILE` is ignored); a hand-run `serve` or
  legacy launch may name another. The gateway's chain head is process-local and assumes one writer per ledger
  file: concurrent local sessions can interleave and fork the chain. Until a per-session local ledger (or
  writer lock) exists, serialize local launches or use separate consoles/homes when chains must verify
  independently. The audit-directory guard allows only `<home>/audit` (and subdirectories) or a directory
  outside `LIMES_HOME`; the home, its ancestors and other in-home locations (`sessions`, `ephemeral`, `human`,
  `workspaces`, `audit2`, ...) are refused, so a custom `LIMES_AUDIT_FILE` cannot mount session records or
  other console state into the gateway.
- **The gateway is a loopback HTTP server, and it does not authenticate the caller.** Commands share the agent
  network namespace and can `POST 127.0.0.1:18990/v1/chat/completions` directly: the call is forwarded, tokens
  spent, the tree budget bypassed. Each forwarded call appends a ledger line ([audit](audit.md)); a failed
  append is only a 500 under `LIMES_AUDIT_STRICT=1`, so spend is visible outside the ceiling. A token is not a
  secret when host and commands share a uid ([ADR 0003](adr/0003-isolation-gateway.md)); a gateway-side spend
  ceiling is the cheap backstop ([roadmap](roadmap.md)). **Deferred after the split:**
  [ADR 0009](adr/0009-execution-sandbox-split.md) §9 keeps this out of scope; the remaining unauthenticated
  caller is the agent container, which can still spend outside the tree ceiling; concurrent in-flight calls
  overshoot by at most in-flight count × one call.
- **A wrong endpoint is a per-call 502, not a startup diagnostic.** The gateway validates the credential at
  startup but not `LIMES_API_BASE`: an unreachable, misspelled or unparseable base starts the process and
  fails every forwarded call with `502 {"error":{"message":"gateway: the upstream provider is unreachable"}}`,
  while the sidecar keeps serving (`tests/gateway_tests.sh` pins both halves, including that the process is
  not killed). So a typo shows up on the first call and in the ledger, never at boot; nothing restarts the
  sidecar with a corrected environment. There is also no per-call upstream timeout: a blackholing base parks
  the call until the OS gives up (measured: an 8 s client timeout against `192.0.2.1` leaves the gateway
  waiting), so the caller's timeout is the only bound.
- **The credential gateway is not in the action path, and must stay that way.** It was rejected as a place to
  enforce command policy: that would put a decider between the model and its machine, which this design
  refuses to do.

## Console operation and socket launcher

- **A task handle is process-local; its record is not.** After a restart the handle is gone (nothing to wait on
  or cancel), but `log/tasks/index.jsonl` keeps what each task did, and a resumed session replays it: `poll`
  answers the recorded exit code, summary or cancellation instead of "unknown task". A task the process died
  in the middle of is recorded as *unfinished*, not as never existing — the model asked for the work and its
  log file may still hold output. Only the most recent 16 records are replayed.
- **The console container's restart policy is the runtime's, not a supervisor's.** The Windows/Kiri host entry
  creates the console with `HostConfig.RestartPolicy: unless-stopped` by default (`--restart` overrides;
  Compose is not in this path — [ADR 0012](adr/0012-kiri-socket-first.md) update), so the runtime restarts it
  with the same environment and token. Kiri 0.3.3's Engine API has not been exercised for restart policies;
  after a reboot or `kiri engine restart`, `status`/`up` is the recovery path. On Linux, `limes-console start`
  blocks by default and removes the container it started on SIGINT/SIGTERM; `--detach` keeps it running until
  `limes-console down` removes it (no restart policy is installed for the detached container). Neither entry
  is a health supervisor: an unhealthy-but-running console is not restarted, and `start`/`up` probes health at
  start only. Session containers are one-shot and never auto-restarted.
- **Console-launched sessions use the minimal root loop; harnesses, sub-agents and sandbox are CLI/direct
  deployment features.** The create body and socket/K8s launchers do not forward `LIMES_HARNESSES`/
  `LIMES_HARNESS_NAME`, `--allow-subagents`, `LIMES_SANDBOX` or `LIMES_LOCAL_SANDBOX`; the console's
  `SessionGrants.subagents` flag is not consumed by the host. So from the console the model cannot delegate
  to `plan`/experimental loops or spawn sub-agents, and the console always runs `local` without bwrap unless
  the operator changes the deployment. CLI `limes run --allow-subagents` with `LIMES_HARNESSES` remains the
  supported path for those. The console continuation path (socket launcher only) recovers the model, grants,
  spend ceiling and `project_id` from the previous container/launch record and passes `--resume <message>` so
  the host adds its factual recovery briefing and the new task (a legacy session with no journal still runs the
  new task and states that no journal exists); it is person-triggered only — nothing auto-resumes after a
  crash/restart — and it does not change this harness/sub-agent boundary.
- **Providers have no default model.** A session created without `model` falls back to the host's built-in
  `gpt-4o-mini` regardless of the provider's `base_url`/style; the provider row has no model field and the
  console does not forward `LIMES_MODEL` from the environment. Non-OpenAI-compatible providers therefore
  need an explicit per-session `model` (CLI: `LIMES_MODEL`/`--model`); the UI create form offers a model
  field but no provider-derived default.
- **The console starts sessions but does not supervise them.** A launched container or Pod is recorded in
  `console.db` (`launches`) and can be stopped from the UI; no restart, no health reconciliation. Session
  count and spend have per-person start-time guardrails (`LIMES_MAX_SESSIONS_PER_OWNER`,
  `LIMES_MAX_SPEND_USD_PER_OWNER`), not Kubernetes ResourceQuotas or a running-session supervisor. Kubernetes
  Pods run the image entrypoint, so the `LIMES_DONE_FILE` handshake fires and the gateway sidecar exits with
  the agent; the socket (and legacy `local`) launcher passes no gateway exit file, so a local gateway
  container can outlive its agent until stopped or deleted.
- **The console is single-person and has no per-user access control.** One shared bearer token
  (`LIMES_CONSOLE_TOKEN`) authenticates every `/api/*` request; `LIMES_PERSON_LABEL` (default `person`;
  `LIMES_CONSOLE_TOKEN_USER` is removed) is only an attribution label. Every session, registry row and
  secret metadata under the console's home is visible to the token holder, who can start, stop, delete,
  message, configure providers/MCP servers/skills/toolhost, and run retention report/prune; owner fields are
  attribution, not an isolation boundary. Several people with separate views need separate consoles/homes
  (or their own front door before the shared token). No RBAC, no per-registry permissions, no secret reveal.
- **Failed-launch diagnostics are a bounded snapshot, not logs.** For a failed Kubernetes launch the API reports
  the Pod phase, current `agent`/`gateway` container states and at most the newest 10 Pod events, read on
  request from `kubectl get pod` / `get events`; no `kubectl logs` streaming, no previous-container log from
  an earlier restart, no stored event history. A missing/foreign Pod or unanswerable `kubectl` yields no
  diagnostics (never a 500), so a transient failure can leave only the launcher-derived status; enough for
  common startup errors, not a log viewer.
- **The console's K8s human channel is opt-in storage, and soft stop stays unavailable on Kubernetes.** Without
  the shared `LIMES_LAUNCHER_HUMAN_PVC` claim (console `<home>/human`; Pod `/human` `subPath: <session>`
  read-only), `POST /messages` and `POST /human-files` are 501 and the UI disables Send/Attach file.
  `project.md` is written unconditionally under `<home>/human/<session>/` but reaches the Pod only with that
  claim (otherwise the session still works; no refusal, silently not delivered). Human-file bytes and
  `project.md` live on the claim; `human_files` rows in `console.db` on the console PVC (restore the pair).
  P1b repo seeds (incl. `.git`) live on the shared session-records claim; `git` is in the console image;
  clone/push need egress and a token from a Secret file/env or `/config/git.token` (never manifest/DB/source).
  Soft stop stays 501 for Pods (host pid is in another PID namespace); socket sessions have soft stop via
  Engine API (`kill?signal=SIGUSR1`, [architecture](architecture.md#soft-stop-by-launcher)). For a Pod the UI
  calls Stop session: it removes the Pod, keeps the record, and derives `stopped` from the released lock or
  the stop marker. A message is queued for the agent's next turn, not a live interrupt. Multi-node needs real
  RWX claims; the Kustomize component is single-node hostPath.
- **The budget is per session tree, not per fleet.** Two root sessions have two ceilings; a fleet-wide ceiling
  would need an external counter and was deliberately dropped with the shell runtime.
- **The socket launcher has one Windows/Kiri provider E2E, not a compatibility matrix.** On Windows/Kiri 0.3.3
  the console container, socket connection, sibling session containers, gateway and DELETE cleanup ran, first
  with a dummy key (HTTP 401) then the local `zai/glm-5.3` provider through `host.docker.internal`: 3 turns,
  shell `exec.jsonl` exit 0. That E2E predates the generalization to `LIMES_LAUNCHER=socket` +
  `LIMES_LAUNCHER_PROFILE=kiri|docker|podman`; those profiles, Linux `start`, root/non-root users, `down` and
  soft stop via Engine API `kill` are covered by fake-Engine unit tests and the Docker/CI-only smoke, not a
  recorded live run. Continuation is socket-launcher-only and person-triggered (Kiri: a later message replaces
  exited containers and runs the next turn with `--resume`; grants, model, spend ceiling, `project_id` and the
  factual briefing are recovered/passed and unit-tested, but there is no automated live console-to-host
  continuation E2E); K8s and legacy local launchers refuse continuation and use the inbox-only path. The
  console itself does not read the host journal/checkpoint; the host builds the briefing. The socket mount gives
  the console runtime control (single-person trust model); Kiri is
  root-equivalent (its added root group does not change the UID); the Windows entry targets Windows/Kiri only.
  See [Console on Windows and Kiri](kiri-local.md).

## MCP, edge and provider leasing

- **The MCP console credential broker is not a complete OAuth authorization server.** The console stores
  per-server secret values in its secret store and leases them to an authenticated session gateway; static
  bearer/API-key credentials work end to end. OAuth refresh-token custody and automatic refresh are the next
  increment; until then an OAuth-only MCP server needs a pre-exchanged token as its secret. MCP servers are
  person-managed rows in `console.db` (API/UI), not a file, and the secret store must be protected like the
  DB. **Discover tools** (`POST /api/mcp-servers/{name}/discover`) implements an explicit,
  person-triggered `initialize` → `tools/list` probe (JSON or SSE, paginated) and saves the result; there is no
  automatic/background discovery, resource/prompt/notification discovery or OAuth flow. The person can still
  supply or hand-edit the tool list.
- **The MCP CLI is still one request per invocation.** The gateway forwards SSE bytes and the standard
  `/mcp/{server}` route; the console's discovery probe reads JSON/SSE and carries `Mcp-Session-Id` /
  `MCP-Protocol-Version` for that short exchange, but `limes-mcp` itself does not parse event streams or keep a
  session across calls.
- **The socket MCP network path is implemented and unit-tested, not live-tested.** Console and session
  containers share `limes-console-net` (console alias `limes-console`), the gateway gets the internal URL and
  service token, and a wrong/missing session token fails closed. The console owns the DB MCP registry and
  secret store and the console-managed `limes-toolhost` container binds on that network (the container smoke
  checks the console's session env, mounts and `GET /api/tools`), but an end-to-end tool call from a session
  container on a real runtime is not recorded here. Live Kiri evidence predates this path; record a fresh run
  before calling it proven.
- **The credential gateway is deliberately not an MCP/LLM SDK host.** Raw authenticated forwarding, credential
  leases and ledger writes; protocol state, OAuth, tool schemas and provider frameworks belong to `limes-mcp`,
  the console or the edge. See ADR 0015.
- **The optional edge is an adapter, not a conversation store or a second agent runtime.** `limes-edge` maps one
  external request to one limes session and returns that session's final model message. It keeps no OpenAI
  conversation history, does not stream intermediate kernel turns, and exposes ACP/A2A only as task adapters
  (no editor file/terminal bridging, no A2A push notifications). It uses the single person bearer token and
  depends on young 0.x MoonBit protocol packages; treat it as optional deployment surface, not part of the
  gateway's TCB. See [edge/README.md](../edge/README.md).
- **Provider leasing is opt-in per launcher path and the gateway caches no lease yet.** With
  `LIMES_PROVIDER_LEASE=1` (or a console-internal URL and service token configured) the gateway asks the
  console for one provider on every model call; a console outage fails new calls closed rather than using a
  stale or environment key. The lease is not cached; the provider registry is a person-managed DB/UI/API
  surface, and changing the default/provider takes effect on the next lease (not on in-flight calls). The
  legacy `LIMES_API_KEY`/`LIMES_GATEWAY_KEY_FILE` path remains only for console-less Compose/manual gateway
  deployments. See [ADR 0015](adr/0015-lightweight-gateway.md), [ADR 0035](adr/0035-person-console-registries-and-toolhost.md)
  and the provider section of [architecture](architecture.md).
