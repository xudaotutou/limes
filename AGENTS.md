# AGENTS.md

Guidance for AI agents working here. This is a map, not the manual: every statement should
point at a file you can open. Limes v0.21.2, Apache-2.0 ([LICENSE](LICENSE), [NOTICE](NOTICE)).

## What this is

- **One human task, one session tree, one execution boundary.** `limes` runs one root session
  per process; several tasks are several deployments, never a scheduler. A task is the agent
  container/Pod plus an optional sandbox (`LIMES_SANDBOX=local|auto|opensandbox`, default
  `local`; local form `LIMES_LOCAL_SANDBOX=none|auto|bwrap`, default `none`). Remote backends
  are the `SandboxProvider` SPI (OpenSandbox mock-tested; real integration deferred); the
  **local sandbox** (`bwrap` + per-command user/PID namespaces) is the active runtime work.
  In-house **Wasm workloads are deferred** (ADR 0028,
  [docs/wasm-provider.md](docs/wasm-provider.md)); `sandboxd`/UDS was removed in v0.17 —
  `uds`/`tcp` are startup errors; local + provider are the only backends
  ([ADR 0009](docs/adr/0009-execution-sandbox-split.md)).
- **The agent loop lives in a MoonBit WebAssembly component** (`limes-agent.component.wasm`):
  loop, memory policy, time budget and mid-command policy over streaming commands are guest
  code; the host streams chunks and records facts. The **Rust host supplies only capabilities**
  (processes, disk, sockets) plus persistence/metering; the **provider key lives in a gateway
  sidecar** sharing only the agent's network namespace. Neither decides the task.
- **Agent bash basics (closed 2026-12-28).** The prompt states what the host enforces: each
  `exec` is a fresh `bash -lc` in the task workdir (`$PWD`, and `$LIMES_WORKDIR` on the local
  runtime), `cd`/exports do not persist, stdin is `/dev/null`, `timeout_s` defaults to 120,
  combined output is capped at 1 MiB with a truncation marker then `[exit N]`; a shell or
  agent task's `workdir` must stay inside the task workdir (relative, or absolute within it;
  created if missing; `..` and symlinks refused), and a shell task's log path is shown as
  `$LIMES_SESSION_DIR/log/tasks/<id>.out`; `background:true` on `exec` is a plain shell task
  and `stop_on`/`hang_s`/`stream` with it are rejected rather than dropped. A plain or batch
  command that hits its deadline keeps the output printed before it plus
  `[killed after Ns timeout]` and exit 124 (matching `execute-until`/OpenSandbox), and plain/
  batch commands close stdin. Unsupported fields are refused with typed reasons instead of
  silently dropped: `exec`/batch `workdir`/`env` (`bad-workdir`/`bad-env`), batch/task/done
  stop fields (`bad-batch-watch`/`bad-task-watch`/`bad-watch`), top-level batch `background`
  (`bad-batch-background`; per-command background is still accepted), mixed background/
  foreground batches (`bad-batch-mix`), task `background` (`bad-background`), task `env`
  (`bad-env`), non-spawn task `workdir` (`bad-workdir`, it belongs on a spawn), non-boolean
  `background` and non-string `workdir`; watch fields on batch/task/background/done are
  refused by presence (including `null`/`false`/empty), while `background:null` and
  `workdir:null` still count as absent. A **local** shell task that hits its `timeout_s`
  still ends `Cancelled` (lifecycle unchanged; WIT has no timeout state), but the timeout is
  a durable host fact: its log ends with `[killed after Ns timeout]`, its task ledger
  (`log/tasks/index.jsonl`) end event and the session journal `task.finished` carry
  `"timed_out": true` (absent for an explicit cancel/person stop; replayed from the ledger;
  `task all` records terminal journal facts just like poll/wait/cancel);
  a remote provider's timeout state/log URL is provider-side (OpenSandbox maps exit 124 to
  Done, no host marker or `timed_out`). `task all` prints a finished shell task's log path
  once, and
  `journal` `task.requested` carries the requested `workdir` (null or string); the resolved
  directory is recorded in a local shell task's `exec_log` and in an agent task's child
  command facts when it runs commands, while a remote shell task's provider `cwd` is not
  recorded and `task.started` has no workdir.
  Task `workdir` is constrained inside the session workdir so bwrap cannot be made to bind
  the session root or another host directory; `bwrap` also refuses a workdir equal to/inside
  the session or a symlink. A nested CLI `LIMES_HOME` inside the workdir is hidden with a
  fresh tmpfs after the workdir bind (`memory/`, `log/tasks/`, `skills/` and catalogs are
  bound back inside); when `LIMES_HOME` *is* the workdir the private home trees (`sessions/`,
  `human/`, `audit/`, `files/`, `uploads/`, `workspaces/`, `ephemeral/`, `mcp/`, `tools/`)
  are hidden with tmpfs and existing `console.db`, `console.db-wal`, `console.db-shm` and
  `host-bridge.json` are replaced with a read-only `/dev/null` bind, while the model's own
  files in the workdir stay visible (an entry named like one of those private trees/files is
  treated as host state and hidden, so keep `LIMES_WORKDIR` separate from `LIMES_HOME` for a
  clean model tree); a home outside the workdir needs no hiding. `work.execute` and
  batch still take no per-command workdir/env (sending either is rejected; use `cd`/inline
  env or a task's `workdir`); remote shell tasks take an absolute POSIX sandbox `workdir`
  (trimmed; must start `/`; relative/Windows paths refused) and pass it as provider `cwd`
  (OpenSandbox; no local containment/creation, and a remote provider may keep its own
  env/timeout state/log URL); agent tasks are always resolved locally and their child commands
  under a remote provider use the provider's session cwd. Freehand check:
  [architecture — Agent shell contract](docs/architecture.md#agent-shell-contract) (the prompt
  states capabilities/bounds/facts, not workflow advice; no auto-retry/approval/compaction/
  auto-capture). Tests: `tests/host_tests.sh` (fresh-shell stdin
  EOF, timeout partial output, shell-task workdir + `$LIMES_WORKDIR` parity, escaping
  workdirs rejected for shell and agent tasks, unsupported fields (including mixed batches and
  non-spawn workdir) rejected with no command run and rejected workdirs start no task/agent
  session, batch stdin EOF + timeout partial output/marker, timed-out task log marker without
  a blank line, timeout `timed_out: true` in journal and task ledger, cancel log no marker and
  no `timed_out`, `journal` requested `workdir`, readable log path, `task all` paths for
  finished shell/running/cancelled/agent tasks, all-background batch handles+logs,
  background+stop rejection), `local_sandbox_tests.sh` (bwrap task
  workdir/session-root/escape, nested `LIMES_HOME` hidden/home-state/tmpfs-session, and
  `LIMES_HOME == workdir` private trees/`console.db` hidden while the model's own file stays
  writable), a Rust unit test
  (`plain_exec_deadline_timeout_keeps_partial_output`), bwrap unit tests, and
  `kernel/src/prompt_test.mbt` (contract).
- **The console** is a MoonBit control plane on MoonBack 0.9.0 (`console/`): it serves the
  browser UI, reads session files and starts sessions through its launcher, owns the file store,
  and owns the person-managed **Providers / MCP servers / Skills / secret metadata / toolhost**
  registries plus the console secret store; it leases one provider to each session gateway and
  leases MCP credentials. It **always runs in a container**
  ([ADR 0030](docs/adr/0030-containerized-console-and-socket-launcher.md)):
  `limes-console setup`/`start`/`down` (Linux) and `tools/limes-launcher up`/`down`
  (Windows/Kiri and macOS Docker Desktop/OrbStack/Colima) start `limes-console:dev`;
  single-host sessions go only through the socket launcher
  (`LIMES_LAUNCHER=socket`) or `LIMES_LAUNCHER=k8s`; the legacy host-CLI launcher is
  compatibility-only (archived docs: [archive/legacy-host-cli/README.md](archive/legacy-host-cli/README.md)).
  [docs/local-first.md](docs/local-first.md).
- **Session file I/O, P0/P0.1/P1a/P1b/P2** (ADRs 0031/0034): sources (uploads, one Git repo
  or one saved Project), ephemeral work copy, `outputs/`/pinned/declared artifacts and P1a
  human files, patch export and person-initiated push; **P2 (v0.20.0)** ships the local-only
  host bridge behind **Open a folder…** and **Save to folder…**. There are **no host mounts and no live
  folder sync**; PR/`gh`, SSH remotes, force push, zip bundles, live checkouts, multi-repo/
  GitHub App flows, the MCP `record_artifact` call form/workspace-files capability and P3
  connectors remain future. K8s needs the shared/human claims (invariants below;
  [k8s/README.md](k8s/README.md)); [docs/local-first.md](docs/local-first.md#files-and-outputs).
- **Control-plane store: SQLite WAL `console.db`** (Phase 1,
  [ADR 0032](docs/adr/0032-sqlite-wal-control-plane-store.md); **schema v7** via
  [ADR 0037](docs/adr/0037-durable-and-sqlite-layers.md) wave 4 — v6 audit detail via
  [ADR 0036](docs/adr/0036-console-audit-detail.md), v5 since v0.21.0 via
  [ADR 0035](docs/adr/0035-person-console-registries-and-toolhost.md)): launches, `request_id`
  idempotency, quota/retention inputs, audit, file-facts metadata, the person-managed
  `providers`/`provider_sessions`/`mcp_servers`/`mcp_server_sessions`/`skills`/`secrets`
  (metadata only)/`toolhost` tables and the **schema-v7 `outbox`** table in
  `<home>/console.db` via `console/db` (the only SQLite caller; `console/core` production code
  does not import it); secret values live in the console secret store
  (`<secrets_dir>/<sec_…>`, local `/config/secrets`), and session records, catalogs and bytes
  stay files. Phase 2 (`session.db`, `usage.db`) and Phase 3 (Postgres) are pending; WAL needs
  local POSIX FS (one replica; single-node K8s in Phase 1).
- **Storage layers: durable facts and the SQLite control plane (ADR 0037).**
  [ADR 0037](docs/adr/0037-durable-and-sqlite-layers.md) sets the **target** layering
  (interfaces → core/ports → durable adapter `console/durable`, repository layer `console/repo`,
  SQLite adapter `console/db`, runtime adapter `console/launcher`), the one-writer-per-fact
  matrix and the Freehand guardrails. Host/gateway/toolhost own their durable facts
  (`sessions/<id>/journal.jsonl` + `checkpoints/`, `audit/usage.jsonl`, managed toolhost
  `<home>/tools/state/idempotency.json`); `console.db` + file stores are the console's.
  **Phase 1:** `console/core` off `console/db` (core `ProviderRecord`/`McpServerRecord`/
  `ActiveToolRecord` + audit sink port installed by `console/server`); the layer gate
  `scripts/check-console-layers.sh` (only `console/db` imports SQLite; `@db` confined to
  `console/db` and `console/repo`; server/launcher direct `@db` **0/0**, ceilings 0/0; core and
  durable off both; **production `console/core` uses no `@fs`**; 7 `ok` lines, **94** production
  files / 8 manifests after wave 5; was 95 at wave 4 and 92 at wave 3); the socket launcher's
  person-triggered continuation via host `--resume` (briefing + new task; legacy no-journal
  session runs the new task and states no journal exists; bare `--resume` still errors; no
  auto-resume/retry/replay, unknown stays unknown); and the managed toolhost's
  `<home>/tools/state` mount/env (survives recreate; still no auto-retry). **Phase 2 (read
  model):** `console/durable` reads the host's journal/checkpoint/transcript read-only
  (tolerant parse, SHA-256 chain, summary/unknown/waits, checkpoint `verified`/`stale`/
  `missing`/`invalid`, newest 200 events with summary/checkpoint over all, warnings) and serves
  **`GET /api/sessions/{id}/journal`** — GET only (`405 Allow: GET`), auth 401 before 404/405,
  400 malformed/traversal id, the same 404 as `/events`, launch-only `200 available:false`,
  body `{session, available, events, summary, checkpoint, warnings}`, no writes/repair/audit
  row/token, no model route/prompt, no advice; a stale checkpoint or unknown start is a fact.
  **Phase 3 (repository layer + core filesystem closure):** `console/repo` holds domain records
  and persistence use cases; `console/server`/`console/launcher` production code calls `@repo`
  (0 direct `@db`, was 131/28); `repo.audit_sink()` backs the audit port; row mapping private
  to repo/db; behavior unchanged. Wave 3 makes production `console/core` **filesystem-free**:
  retention moves to `console/durable/retention.mbt` (only old `ephemeral/` copies; driven by
  the server API and `console/src`), the usage-ledger read to `console/durable/usage_ledger.mbt`
  (core keeps the pure sum; the server composes them), MCP catalog writes to
  `console/durable/mcp_catalog.mbt` behind core's `McpCatalogSink`, and secret read/health to
  `console/durable/secrets.mbt` behind core's `SecretReadPort`; the server installs all ports
  in `build_state`; the layer gate adds core's no-`@fs` rule (7 `ok`, 92 production files / 8
  manifests at wave 3; **95** after wave 4; **94** after wave 5) and the security gate allows
  durable writes only in retention, MCP catalogs, the secret store and the tool artifact store.
  **Phase 2 file-store slice (wave 5):** the console secret store (read/health + write/delete,
  `console/durable/secrets.mbt`) and the tool artifact store (manifest validation +
  candidates/active, `console/durable/tools.mbt`) move out of `console/launcher`; server
  `registries.mbt` calls `@durable` for secret write/delete/`is_secret_id` and
  `tool_control.mbt`/`mcp_registry.mbt` call `@durable` for the tool store and
  `tools_active_nonempty`; `console/launcher/{secrets,tools}.mbt` and their tests are removed
  (10 tests move with the modules: launcher 156→146, durable 27→37; MoonBit total **831**
  at wave 5, **833** after the later Windows-safe test port adds 2 launcher skill-symlink
  tests); durable is the sole secret-value reader/writer (person-action writes, core-port
  reads; no value in DB/audit/logs/argv/catalog/errors) and owns tool candidates/active at
  explicit validated boundaries (model cannot write the store; toolhost reads `active/`
  read-only; at wave 5 active dirs were not yet outbox-backed — **wave 6 adds `sync_tool_active`**);
  production
  durable uses `@afs` (async fs alias) + `x/crypto`, imports no core/repo, no DB and spawns
  nothing (`async/process` + launcher→durable import are test-only); the security gate scans
  `@fs.` and `@afs.` writes and allows durable writes only in
  `console/durable/{retention,mcp_catalog,secrets,tools}.mbt`; production files are **94** (net
  −1) and layer gate 7 `ok`, 94 files / 8 manifests; no schema/API/route/audit/WIT change.
  **Phase 4 second projection — tool active dirs + DB-first revoke (wave 6):** the outbox now
  tracks two derived projections in schema-v7 rows: `refresh_mcp_catalogs` (`mcp/catalogs`) and
  `sync_tool_active` (`tools/active`; new constants in db/repo). `activate_tool`/`revoke_tool`
  enqueue **two rows each in one transaction** (refresh then sync; failure of either rolls the
  tool/grant/revocation back); the other four mutations still enqueue one refresh row.
  `console/durable/tools.mbt` adds `read_tool_candidate_artifact` (validated candidate read;
  operator grant uses durable instead of a server `@fs` reader) and `sync_active_tools` (full
  idempotent active-dir sync from DB active tools + candidates: requires each candidate
  manifest name to match the desired DB name (mismatch is a per-tool error, last-good
  preserved), removes stale/orphan/hidden entries, materializes desired tools atomically
  0755/0644, joins per-tool errors, preserves last-good dirs, refuses symlinked roots, empty
  specs create no dirs and empty an existing active root, including manually placed entries,
  candidates never deleted). Server `mcp_registry.mbt` adds
  `load_active_tool_specs`/`sync_tool_active_dirs`/`refresh_tool_active_dirs` and the
  package-level process-local `@async.Mutex` `tool_active_lock`; `tool_control.mbt` runs the
  full sync after committed activation/auto-activation and revokes **DB-first**
  (`repo.revoke_tool` before active-dir work; DB failure leaves dir/500; committed revoke with
  sync failure returns 200, DB revoked; catalog removes tool when its refresh succeeds; failed
  sync row repaired when a later boundary/reconcile succeeds; a later control-event/DB-read
  failure after commit can still 500; residual stale-dir risk if removal keeps failing).
  **Concurrency (reviewer P1):** the lock is acquired before the pending/live status check
  and held across candidate/pre-materialize, the DB fact commit (activate/revoke) and the
  active-dir sync + `sync_tool_active` marks for person grant, auto `propose_and_activate`,
  revoke, the reconciler's sync branch and startup refresh; a concurrent second grant sees
  the committed state (one 200, one 409), a stale DB snapshot cannot re-materialize a revoked
  tool or mark newer rows done, and failed activation rollback is a **DB-derived refresh**
  (no blind `remove_active_tool`), preserving other active tools and removing the pending
  orphan. The lock is process-local (single console process per home; no cross-process
  coordination). `outbox.mbt` reconciles `sync_tool_active` (DB active tools → durable sync →
  marks only the group's ids; load/sync failure = failed fact 200; only outbox-table errors
  500; no DB facts/grants/toolhost/audit/journal, no toolhost start/stop); both actions at most
  once per batch. Startup runs `refresh_tool_active_dirs` **before** the existing lazy toolhost
  start/refresh check (so DB-active dirs are repaired and stale/orphan entries removed before
  the "active nonempty" check), then existing lazy rule (may start managed toolhost when
  DB-active tools remain; sync itself never starts/stops), provider reload, catalog refresh,
  report; fresh home baseline stays one done toolhost row and no `tools/`/`tools/active` dirs.
  Warning text now ends `retries host-owned projection writes (MCP catalogs, tool active
  dirs)`. Freehand: DB active rows decide the desired set; candidates authority; active dirs
  derived/outbox-backed; outbox rows/`last_error` person-token/console-log only (may name
  catalog/active/candidate path; no secret/argv); model cannot write store and gets no new
  route/prompt/tool/capability; no auto-enable/grant/capture/adopt/resume/replay; no
  background loop; startup sync itself no toolhost action. Schema stays **v7** (no bump; older
  wave-5 v7 console marks `sync_tool_active` unknown-action failed and does not maintain
  active dirs). **Residuals, stated honestly:** last-good active bytes for a DB-active tool can
  still be served by a hot-reloading toolhost while its candidate read fails until repair;
  lstat errors other than not-found are treated as Unknown/absent (host FS EACCES/EIO edge; a
  sync could mark done with inaccessible remnants); startup sync failure does not block the
  lazy toolhost start (stale dirs may keep/start it); candidate read is lstat-then-read
  (host-tamper TOCTOU); the toolhost scans hidden/symlinked entries (pre-existing). Tests
  after wave 6 (+16: db +1, repo +1, durable +5, server +9): **849** MoonBit (console **560**:
  server **104**, db **58**, repo **3**, durable **42**, launcher **148**; native **622**);
  shell **1931**, Node **151**, production **94**, layer 7 `ok`/94/8 unchanged.
  **Phase 4 first vertical slice (wave 4):** `console.db` schema **v7** adds the
  transactional `outbox` table/index (v6→v7 only adds it; rows/triggers preserved; fresh DB at
  v7; older console refuses v7); `console/db` enqueues one `refresh_mcp_catalogs` row in the
  same transaction as each of six facts (`upsert_mcp_server`, `delete_mcp_server`,
  `set_mcp_server_allowlist`, `activate_tool`, `revoke_tool`, `save_toolhost`; upserts/allowlist
  re-sets/toolhost saves enqueue conservatively even when values are unchanged, a missing delete
  or rolled-back DB transaction enqueues nothing, a failed outbox insert rolls the fact back; a
  failed server request can leave a pending row from an intermediate write, resolved at the next
  boundary);
  `console/repo/outbox.mbt` exposes read/mark/count use cases (no public enqueue; repo now has
  2 tests at wave 4, 3 after wave 6); `console/server/outbox.mbt` adds `GET,HEAD /api/outbox` (facts: status default
  `open`, limit 50/max 200, summary always, detail parsed) and the strictly person-triggered
  `POST /api/outbox/reconcile` (limit 20/max 100, id=`ASC` bounded batch, materializes MCP
  catalogs once per batch, marks rows done/failed, unknown actions failed factually, `200` facts
  on materialization failure/`500` only outbox-table read/mark errors, idempotent for the
  produced action, no audit row/model route; an effective-control/registry load failure or
  catalog write failure is a failed fact with `200`);
  `refresh_mcp_registry` materializes when the effective signature changed **or** an open
  refresh row exists (an enqueued row always forces a write; deleted catalogs repair), advances
  the signature only after success, marks done/failed, and with unchanged signature + zero open
  rows does no file I/O; a materialization failure warns, leaves the signature unadvanced and
  marks open rows failed (global/session writes are both attempted, so a partial failure may
  leave one new file; catalogs are non-authoritative and the next boundary repairs); startup
  runs the existing explicit-boundary refresh, which can materialize catalogs and resolve open
  refresh rows, then warns when pending+failed > 0 and never calls the reconcile API; a fresh
  home records one `toolhost` row at startup and marks it done. No outbox row or `last_error` is
  exposed through a model route, prompt, tool, capability or catalog; the outbox API is
  person-token only and adds no new mount. Locally the agent gets `<home>` read-only at
  `/state`; `console.db` is `0600` there, so readability follows the existing uid/permissions
  and mount boundary (ADR 0032), not an outbox-specific gate. `last_error` is bounded factual
  text with no secret/credential/value/argv, may name the failed catalog path, and is visible
  only to the person-token API/console log. **Waves 4/6 cover two outbox-backed projections —
  MCP catalogs and tool active dirs**; other cross-store projections still use
  explicit-boundary materialization + rollback-on-known-error. After wave 6 the old tool-revoke
  "remove active dir before DB revoke" gap is replaced by DB-first + visible pending repair (a
  persistently failing removal can leave a stale dir a hot-reloading toolhost may still serve
  until a boundary/reconcile succeeds; if removal keeps failing, startup sync also fails and the
  lazy rule may still see the stale dir); the pre-existing toolhost start/stop-before-row gap
  remains. Outbox rows are never pruned yet; there is no outbox UI and no background loop/
  automatic reconciler. **Still pending, stated honestly:** the **remaining main file/blob
  store** (uploads/sources/workspaces/snapshots/declared-artifact manifest/Git seeds/projects/
  push/skills bytes/human files) is still in `console/launcher` (waves 5–6 moved the secret
  store, tool artifact store and active-dir projection to durable/outbox; launcher is not yet
  runtime-only); tool manifest validation moved to durable rather than core (policy/validation
  placement debt); other cross-store projections have no outbox row yet; a failed revoke-dir
  removal can leave a stale dir risk; no journal UI (API only); the target repository/runtime
  ports for the remaining file/store operations and the Postgres seam; the rest of Phase 4
  (outbox rows for other cross-store projections, outbox pruning, UI, background/automatic
  reconciler retry); K8s toolhost lifecycle/skill delivery parked. DB is not a task queue/planner; no auto-enable/disable/grant/capture;
  secret values never in `console.db` or durable JSON (the durable secret store is files outside `<home>`); the read model projects journal/checkpoint/transcript only (not
  usage ledger/toolhost state), and `console/repo` carries no task policy (only persistence
  guards + outbox read/mark use cases), spawns nothing, writes no files and never reads secrets/keys.
- **One principal: person (ADR 0035).** `LIMES_PERSON_LABEL` (default `person`) labels the
  one authenticated principal in owner, audit and gateway-ledger fields; there is no operator
  role and no RBAC. The console's **Providers / MCP / Skills / Toolhost / Secrets / Retention**
  views (person APIs `/api/providers`, `/api/mcp-servers`, `/api/secrets`, `/api/skills`,
  `/api/toolhost`, `/api/retention`; per-session provider override read/set/clear via
  `GET,PUT /api/sessions/{id}/provider`; `POST /api/mcp-servers/{name}/discover`) manage the
  registries; credentials are write-only and referenced by secret id; MCP servers may be
  stored with `tools: []` and explicitly probed with **Discover tools** (`initialize` →
  `tools/list`, JSON/SSE, paginated) on request — never automatically; skills are imported from Git into `<home>/skills/` and mounted
  read-only at `/skills`; the local console manages a `limes-toolhost` container from the
  dedicated `ghcr.io/xudaotutou/limes-toolhost` image (`limes-toolhost:dev`), with
  `LIMES_TOOLHOST_URL` only as an external override. K8s toolhost lifecycle and skill delivery
  are explicitly out of scope this iteration. Old operator-role files/envs
  (`LIMES_PROVIDER_CONFIG_FILE`/`LIMES_PROVIDER_SECRETS_DIR`, `LIMES_MCP_CONFIG_FILE`/
  `LIMES_MCP_SECRETS_DIR`, `provider.key` requirement, `LIMES_LAUNCHER_SKILLS_CONFIGMAP` local
  path, `LIMES_CONSOLE_TOKEN_USER`) are deleted, not imported.
- **Model-proposed tools** (Phase 1, v0.19.0; **Proposals** view v0.19.1; ADR 0033): a model
  proposes a `limes-forge` tool via `limes_control`/`tool.propose`; the console
  validates/materializes it, pure-compute tools auto-activate under policy, and capability
  requests wait for the person's grant in **Proposals** (or `/api/tool-proposals`). **No typed
  `tools` sixth import** (rejected, ADR 0029): the constrained `limes-mcp` bridge is the call
  path and the five imports stay final.
  [docs/mcp.md](docs/mcp.md#model-proposed-tools-adr-0033-phase-1).
- Read [README.md](README.md), then [docs/architecture.md](docs/architecture.md) for the four
  boundaries; [docs/development.md](docs/development.md) has the layout;
  [docs/limitations.md](docs/limitations.md) and [docs/roadmap.md](docs/roadmap.md) say what is
  not solved and what is next.

## Repository map

| path | what it is |
|---|---|
| `crates/` | the six Rust crates, one Cargo workspace (root `Cargo.toml`, `Cargo.lock`, `target/`): `host`, `session`, `mcp`, `audit`, `tool-contract`, `toolhost`; every cargo command runs from the root. Rust is the exception, not the default — see [Choosing a language](#choosing-a-language). |
| `crates/host/` | `limes`: Rust binary embedding wasmtime 51; serves the component's imports, persists sessions, calls the model, meters spend. CLI `main.rs`/`cli.rs` (explicit `run --session <id> --resume [task]`: factual briefing + optional new task, legacy no-journal handled, no auto-resume/retry), durable journal `journal.rs` (`journal.jsonl`, verified checkpoints, `limes journal --summary`); capabilities `agent_host.rs`; tasks/sub-agents `tasks.rs`; executor seam + provider SPI `sandbox.rs`, OpenSandbox `sandbox_opensandbox.rs`, bubblewrap `bwrap.rs`. |
| `kernel/` | the MoonBit components: `loop/` the one loop (entry `agent/` = `minimal`; `harnesses/{plan,code,verify,research,code-moonbit}/`, plan supported, others experimental opt-in), `src/` protocol + prompt, `interface/` imports, `wit/` + `wit-agent/` contracts, `gen*/` committed wit-bindgen output, `async-core/` vendored async runtime (Apache-2.0 headers). |
| `gateway/` | credential gateway: MoonBit module (`gateway/src/main.mbt`, `preferred_target = "native"`) holding the key, forwarding HTTP, running no command, optionally masking/restoring secrets (`LIMES_GATEWAY_REDACT`, `redact.mbt`), appending only its usage ledger. Builds `limes-llm-gateway` (glibc; host + `just check`) and `...-musl` (Alpine); TLS dlopens `libssl.so.3`, so the image installs `libssl3` and the artifacts are not interchangeable. [gateway/README.md](gateway/README.md), [ADR 0003](docs/adr/0003-isolation-gateway.md). |
| `console/` | MoonBit console module (`preferred_target = "native"`, MoonBack 0.9.0 + `moonbitlang/x`), **eight packages**: `src/` (executable, host `setup`/`start`/`down`, `serve`, CLI `cli.mbt`; **P2 host bridge** `bridge.mbt`, lifecycle `start.mbt`/`bootstrap.mbt`; no `provider.key` setup); `server/` (only MoonBack importer; `/api/projects`, `/export/patch`, `/push`, `/mcp`, `/api/tool-proposals`, the schema-v6 audit read API `GET,HEAD /api/audit` (`audit.mbt`), the read-only durable-facts route `GET /api/sessions/{id}/journal` (`durable_facts.mbt`), the schema-v7 outbox facts API `GET,HEAD /api/outbox` + person-triggered `POST /api/outbox/reconcile` (`outbox.mbt`; bounded/idempotent host-owned MCP-catalog and tool-active-dir materialization only, DB-first revoke, startup active-dir sync before the lazy toolhost rule, no background/automatic reconciler, no audit row/model route), and ADR 0035 person APIs `/api/providers`, `/api/mcp-servers`, `/api/secrets`, `/api/skills`, `/api/toolhost`; streams uploads to `launcher`; calls `@repo`/`@durable`, no direct `@db`; installs the audit sink, `McpCatalogSink` and `SecretReadPort` in `build_state`; owns `mcp_registry.mbt` explicit-boundary materialization/signature/outbox marking + startup outbox warning; wave 5 calls `@durable` for secret write/delete/`is_secret_id` and the tool artifact store/`tools_active_nonempty`; wave 6 adds the `sync_tool_active` reconciler branch, startup/explicit-boundary active-dir sync before the lazy toolhost rule, DB-first revoke and durable candidate read for operator grant); `core/` (config incl. `LIMES_PERSON_LABEL`/`LIMES_CONSOLE_SECRETS_DIR`/`LIMES_TOOLHOST_*` and `LIMES_HOST_BRIDGE_URL`/`_TOKEN` validation/redaction, auth, 25-action audit with schema-v6 target `detail` through the composition-installed `ConsoleAuditSink` port, `McpCatalogSink` and `SecretReadPort` — **no `console/db` import and no `@fs` I/O in production** (ADR 0037), pure `secret_id_is_valid` + pure quota sum, provider/MCP control over core `ProviderRecord`/`McpServerRecord`/`ActiveToolRecord` + the secret store, catalog content/validation); `server/` also owns `mcp_registry.mbt` (repository record → core record mapping) and installs all ports; `launcher/` (socket launcher: Engine API, `kiri`/`docker`/`podman`, soft stop; **person-triggered continuation** `continue_session` → `SessionSpec.resume` → `--resume` (K8s/local refuse); managed local `limes-toolhost` container `toolhost.mbt` with `<home>/tools/state:/state` rw + `LIMES_TOOLHOST_STATE`; Git-imported skills `skills.mbt` with enable/disable renames, rollback-safe multi-skill import and staged delete; legacy host-CLI; K8s Pods; remaining main file store `files.mbt`, P1a `human_files.mbt`, declared `artifact_manifest.mbt`, P1b `git.mbt` — clone, push, projects/`project.md`; **no secret-store or tool-artifact module since wave 5** (those moved to durable; launcher imports durable test-only); calls `@repo`, no direct `@db`); `db/` (SQLite adapter, only SQLite caller via `moonbit-community/sqlite3@0.2.5` — SQLite 3.49.1, native+wasm, Apache-2.0; schema v1–v7 + migrations, legacy importer, launches/audit/file-facts/`human_files`/`projects`/Git/tool APIs, registry APIs `registry.mbt` for providers/MCP servers/skills/secrets metadata/toolhost, and `outbox.mbt` — schema-v7 outbox table/index, same-transaction enqueue for six MCP/tool/toolhost facts (four single refresh rows; `activate_tool`/`revoke_tool` two rows each: refresh + `sync_tool_active`), list/count/mark, bounded factual `last_error`, no secrets); `repo/` (ADR 0037 Phase 3 repository layer: domain records + persistence use cases over `console/db`, `repo.audit_sink()` for core's audit port, row mapping private to repo/db; wave 4 adds `outbox.mbt` read/mark/count use cases + action/target constants, no public enqueue, and `outbox_wbtest.mbt` (repo now has 3 tests); no task policy (only persistence guards + outbox read/mark)/spawn/file-writes/secrets); `durable/` (ADR 0037 Phase 2 read model over host `journal.jsonl`/`checkpoints/latest.json`/`memory/transcript.json`: tolerant parse, hash-chain/checkpoint verification, summary/unknown/waits, newest 200 events with summary/checkpoint over all, warnings; no writes to journal/checkpoint; plus phase-3/5 file adapters: `retention.mbt` (ephemeral-only sweep), `mcp_catalog.mbt` (derived catalogs via core port; outbox-backed from wave 4), `usage_ledger.mbt` (read), **`secrets.mbt`** (sole secret store: read/health + write/delete from wave 5; async fs alias `@afs`), **`tools.mbt`** (manifest validation + candidates/active artifact store from wave 5; wave 6 adds `read_tool_candidate_artifact` + `sync_active_tools` for the active-dir outbox projection; async fs alias `@afs`); production imports no core/repo, no DB, spawns nothing; `async/process` + launcher→durable are test-only; the **remaining main file store remains in `console/launcher`**); `src/` calls `@durable.run_periodically` for retention; `tests/` (43-case black-box harness + golden store). [console/README.md](console/README.md), ADRs 0010/0030/0032/0035/0037. |
| `crates/session/` | `limes-session`: Rust session-directory reader for the CLI and `limes watch`; the console reads through `console/session`; both share the golden harness and fixtures. |
| `crates/mcp/`, `crates/audit/` | `limes-mcp` (JSON-RPC through the gateway, no credential); `limes-audit` (independent verifier of hash-chained ledgers/exec records). |
| `crates/tool-contract/`, `crates/toolhost/` | verifier side of the tool plane: manifest/digest/policy contract and the digest-verifying runner (`limes-toolhost`; `register` admin helper; shells to `moonrun`). Serves explicit manifests (`serve <manifest...>`) or a console-materialized directory (`serve --tools-dir <DIR>`, `/mcp/<name>`, hot reload; Phase 1 path) with no DB, compiler or key. Durable idempotency facts (`LIMES_TOOLHOST_STATE`; the console-managed container uses `/state/idempotency.json` on `<home>/tools/state`): started/succeeded/failed/unknown, no auto-retry. Not in the runtime image; ships in `limes:code-moonbit`, the dedicated `ghcr.io/xudaotutou/limes-toolhost` release image (local `limes-toolhost:dev`), and is managed locally by the console (ADRs 0017/0018/0029/0033/0035/0037). |
| `forge/` | builder side: `limes-forge` (MoonBit, native) builds a `.mbtx` via `moon`, digests source + Wasm, writes `dist/tool.manifest.json`, tests through toolhost. In `limes:code-moonbit`, not the runtime image; never holds a credential. ADR 0022 §3, ADR 0029. |
| `edge/` | optional MoonBit ASGI process: OpenAI/Anthropic, ACP, A2A, Agent Skills adapters over the console API; holds the console bearer token, no provider key/loop policy; not deployed by default (`just edge-test`). |
| `schemas/` | cross-language JSON Schemas: `session-capabilities.v1.json`, `tool-manifest.v1.json` (the schema, not a parser, is truth). `limes-forge` compiles the manifest schema in (`just schemas`, gated by `schemas-check`); the Rust verifier keeps its own parser; both pinned to `tests/fixtures/schemas/tool-manifest/`. [schemas/README.md](schemas/README.md). |
| `tools/limes-launcher/` | **Windows/Kiri and macOS host entry** (Node stdlib only): `up`/`down`/`status` start `limes-console:dev` via Kiri 0.3.4's `/run/kiri/docker.sock` and `\\.\pipe\kiri` named-pipe transport (direct WSL path binds) or the retained legacy Kiri 0.3.3 `/mnt/wsl/kiri/sockets/<distro>/docker.sock` roots layout (`profile=kiri`), or, on macOS, Docker Desktop/OrbStack/Colima (Unix-socket transport in `lib/unix.mjs`, `lib/darwin.mjs`; state in the `limes-console-state` volume, config in `~/.config/limes`, root console + `LIMES_LAUNCHER_USER` sessions); Linux counterpart `limes-console setup`/`start`/`down` ([docs/kiri-local.md](docs/kiri-local.md)). Forwards `LIMES_PERSON_LABEL`/`LIMES_TOOLHOST_IMAGE`/`LIMES_LAUNCHER_USER`, quotas/retention/file limits/toolhost knobs, fixed audit path and SELinux off; mounts `<config>/secrets` rw; cleans up a stale owned `limes-toolhost` on `up`/`down`. **P2 host bridge**: `lib/bridge.mjs` + `lib/bridge-main.mjs`, `<stateDir>/host-bridge.json` (`0600`, no token), PowerShell `FolderBrowserDialog` / `osascript` pickers (injectable `LIMES_HOST_BRIDGE_PICKER`), `test/bridge.test.mjs` + `darwin.test.mjs` + `entry`/`args`/`cli`/`wsl` (151 tests via Bun; 151 pass on POSIX, 138 pass + 13 POSIX-only skips on Windows); [tools/limes-launcher/README.md](tools/limes-launcher/README.md). |
| `ui/` | browser UI (MoonBit + luna, one static ES module); person **Proposals** view (`proposals.mbt`, v0.19.1; separate from read-only Tools panel), ADR 0035 **Providers / MCP / Skills / Toolhost** views plus **Secrets** and **Retention** (`registries.mbt`, `retention.mbt`, `registries_styles.mbt`; shared credential modes, metadata-only secret list/create/delete, optional MCP tools list, Git skill import, toolhost status/start/stop/restart, two-step retention prune), the session provider control and the New-session pre-launch provider choice + js/wire tests. **P2** `ui/src/bridge.mbt` (wired in `main.mbt`/`files.mbt`): `GET /api/host` parsing, bridge client (CORS bearer token, never console token), **Open a folder…**/**Save to folder…** flows, fake-bridge jsdom tests. **CSS**: `index.html` is a **1,831 B** base/token layer only (11 selectors/39 declarations; no view selector, `@media`, keyframe); all views use the **Luna CSS Style API** in five modules (`styles.mbt` + shared/Proposals/registry `luna_styles()`/`luna_css()`/`install_luna_styles()`, `shell_styles.mbt`, `files_styles.mbt`, `bridge_styles.mbt`), one `#luna-css` sheet; `moon.pkg` imports `mizchi/luna/x/css`; the whole page is mounted once and updates fine-grained through shared reactive components in `components.mbt` (`for_each`/`index_each`/`show`/`text_dyn`/`attr_dynamic*`; no root whole-page `render_to`); Providers/MCP credential modes (`keep`/`new`/`existing`/`clear`), provider `enabled`/`api_tags`/`anthropic_version`/`credential_health`, credential-file health warnings on the provider/MCP/Secrets cards, the Proposals pending badge + toolhost refresh before the list, Secrets and Retention views, and the session provider override are included; `build/ui/app.js` is **1,767,609 B** on main after v0.21.2 (v0.21.2 tag: **1,746,880 B**; v0.20.0: **1,423,796 B**); five style modules / **260** styles / **251** helpers, sheet **8,678 B** / **291** atomic rules / **22** media blocks. [ui/README.md](ui/README.md). |
| `skills/`, `human/` | the shipped reference skill catalog in the repository (reference `SKILL.md` packages such as `create-tool` and `jj`, usable as a source repo for console import; not baked into the runtime/toolhost images — local/socket sessions see only `<home>/skills/`, the person's Git-imported skills, mounted read-only at `/skills`); `human/` holds the one file a person writes (`inbox.jsonl`, read-only mount). |
| `k8s/` | Kustomize overlays (`magpie-in-cluster`, `magpie-external`) over `deploy/kustomization.yaml` (GHCR images, launcher base/style). `session-storage-single-node` adds PVs/PVCs (`limes-session-records`, `limes-usage-ledger`, `limes-human-channels`): file/repo sources take the session-records claim (`LIMES_LAUNCHER_STATE_PVC`; console `/state/workspaces` + `/state/ephemeral`; Pod `/work` = `workspaces/<session>`; single-node; repo seeds incl. `.git`); `console.db` (+`-wal`/`-shm`; v7, including outbox rows) and snapshot blobs stay on the console's own `limes-console-state` PVC (WAL local POSIX FS); human bytes/`project.md` on the human claim; `human_files`/`projects`/Git/registry rows in `console.db`; console secret values on the `limes-console-secrets` RWO PVC at `/config/secrets` (`LIMES_CONSOLE_SECRETS_DIR`; init container `limes-console-secrets-perms` chowns/chmods it to `1000:1000` `0700`; console-only, never a session Pod; back up with `console.db`). Provider lease is accepted without a key Secret; setting the MCP internal URL/token pair auto-enables leasing and a configured key Secret is ignored with a startup warning. Sources are off without the records claim; human-file attach/messages 501 without the human claim (project sessions start; `project.md` then doesn't reach the Pod). `tools/*` + MCP catalogs on `limes-console-state`; optional `deploy/toolhost-k8s.example.yaml` mounts it read-only for `--tools-dir`; `LIMES_TOOLHOST_URL`/`LIMES_TOOL_AUTO_GLOBAL`/`LIMES_TOOL_PROPOSALS`; Git token from Secret file/env (or `/config/git.token`), never manifest/DB/source. **K8s toolhost lifecycle and skill delivery remain out of scope** (ADR 0035): toolhost-example and skills ConfigMap shapes stay; the DB registries work wherever the console runs. [k8s/README.md](k8s/README.md). |
| `deploy/` | manifests + `deploy/container/` images: `Containerfile` (runtime: Alpine + `libssl3` + static `limes`/`limes-mcp`/`limes-audit`, musl gateway, components; + `.toolbox`), `Containerfile.code-moonbit` (builder: Debian + MoonBit + forge/toolhost; glibc gateway), `Containerfile.toolhost` (toolhost + `moonrun`, no compiler/key; dev tag `limes-toolhost:dev`, released as `ghcr.io/xudaotutou/limes-toolhost`), `Containerfile.console` (console + `build/ui` + curl + `git`; kubectl unless `WITH_KUBECTL=0`), `Containerfile.console-image` (builder stage), `Containerfile.sandbox` (`limes-sandbox:dev`), `entry.sh`, hardened `run.sh`; `deploy/opensandbox/` profiles; `deploy/toolhost-k8s.example.yaml` (not in Kustomize base; K8s toolhost lifecycle unchanged/out of scope in v0.21.0); `compose.sandbox.yaml` removed with `sandboxd`. |
| `tests/`, `bench/` | offline suites, mocks and fixtures: `harness_conformance.sh`, `local_sandbox_tests.sh` (bwrap), `tool_artifact_tests.sh`, `tool_loop_tests.sh`, `host_bridge_tests.sh` (P2 E2E, 382 checks; in `just check`), `crates/host/tests/provider_conformance.rs`; `console_container_tests.sh` (`just console-container-test`) is the **Docker/CI-only** console + socket-launcher smoke (not in `just check`; CI `packaging` + release `publish`; skips without Docker) covering ADR 0031 files and P2 `host_bridge`; benchmarks + `bench/harness-arms.sh`. |
| `scripts/` | `check_imports.sh`, `check-docs.sh` + `check-doc-anchors.py` (docs link/anchor/count gates), `check-deploy-state.sh`, `check-console-security.sh` (source gate: key naming, process spawn, write allow-list, MoonBack confinement), **`check-console-layers.sh`** (ADR 0037 layer gate: only `console/db` imports SQLite; `@db` confined to `console/db` and `console/repo`; `console/core` and `console/durable` off both; production `console/core` uses no `@fs`; server/launcher `@db` **0/0** with 0/0 ceilings; 7 `ok` lines, 94 production files / 8 manifests), `check-names.sh`, `workspace-scan.sh`, `gen-abi-shim.sh`, `console-moon-smoke.sh`, `mooncc`/`mooncc-host`/`mooncc-musl`, `opensandbox-poc.sh`. |
| `docs/` | prose docs + `docs/adr/`; indexed by README's Documentation tables; release notes in `docs/releases/`. |
| `build/` | git-ignored output: `components/`, `fixtures/`, `gateway/` (both), `ui/`, `console/limes-console`, `forge/`, `toolhost/`. |
| `.github/workflows/` | `ci.yml` (main/PR/dispatch; parallel `test`, `ui`, `integration`, `packaging`) and `release.yml` (main, `v*` tags, dispatch; `verify`, `artifacts`, `integration`, `publish`; `publish` needs the first three). **Tags run only `release.yml`**; dev-only images, the slim local console variant and `just bindings` are main/PR CI only; release publishes the runtime, full console and toolhost images (the builder image stays CI-only). Jobs/gates: [Tests](#tests). |

There is no `tui/`: the full-screen TUI was removed in v0.14; `limes watch` / `say` / `stop`
are the terminal door now.

## Choosing a language

**MoonBit is the default for new work.** A new process, library, adapter or component is
MoonBit unless it needs one of four named things, and the commit says which
([ADR 0022](docs/adr/0022-moonbit-first-language-policy.md)):

| exception | here | why Rust is the answer |
|---|---|---|
| the agent host | `crates/host` | wasmtime has no MoonBit binding, and the OS layer is exactly what the guest cannot have |
| an independent second implementation | `crates/audit` | one language would let one bug pass both sides of a hash chain |
| an existing sandbox CLI | `crates/mcp` | a 748 KB static binary in the agent image; a rewrite buys churn, not safety |
| the digest-verifying tool runner | `crates/toolhost` | counterpart of the MoonBit control plane's artifact metadata |

"The Rust host is next door" and "the author was already in that crate" are not exceptions.
Existing Rust is **not** ported for its language: a crate moves when it is reworked for another
reason. The reason is measured, not stylistic — on 2026-12-18 a one-file `crates/host` change
cost a **5m12s** release relink and a root `target/` of **11 GB**, against ~2 minutes and
**816 MB** of `_build/` for a MoonBit module on the same machine. The tool plane follows the
rule: `schemas/tool-manifest.v1.json` is the cross-language truth, `limes-forge` is MoonBit
(`forge/`), and `limes-toolhost` stays Rust while it is the verifier. The Wasm runtime family
is `wasmtime` (pinned 51.0.2), in two instantiations that must stay apart: embedded in the host
for the agent loop (five imports, async component model — not a sandbox) and separate for
tools (WASI-only via `moonrun`, own engine/linker at the tool boundary). Wasm **workloads** are
deferred to a mature open-source runtime (ADR 0028); when adopted they must keep the same
separation — own engine/linker, its own container, never the agent's linker. Wasm is not a
kernel boundary; see [docs/wasm-provider.md](docs/wasm-provider.md).

## Build and test

The justfile runs every recipe through `sh` (`set shell := ["sh", "-c"]`), so the usual
toolchain locations on PATH (MoonBit, `~/.cargo/bin`, `~/.local/bin`) resolve as in your shell.
`.github/workflows/ci.yml` pins `WASMTIME_VERSION: 51.0.2` (embedded wasmtime),
`WASM_TOOLS_VERSION: 1.264.0`, `WIT_BINDGEN_VERSION: 0.64.1`, `MOONBIT_VERSION:
1.0.0-rc2+ca74ebe6d` and `just` 1.59.0; `release.yml` pins wasm-tools/MoonBit to the same values.

**Every entry point is a recipe** ([ADR 0022](docs/adr/0022-moonbit-first-language-policy.md)
§4): run `just <recipe>` and document that, never `sh path/to/script.sh`. `just --list` is the
entry surface; `scripts/` and `tests/` are what a recipe calls. The justfile is the only file
that names `sh`; it still needs a POSIX `sh` on PATH (Git Bash on Windows) — the image and the
container entrypoint are the only places that invoke a script directly.

| command | does | needs |
|---|---|---|
| `just check` | all offline checks: MoonBit + shell + Rust suites, fmt/info/schemas checks, source gates (see [Tests](#tests)) | previous `just host`; moon, wasm-tools, cargo, python3 (uv on Windows), node, curl, openssl; bwrap |
| `just test` / `host` / `kernel` | shell suite only / build `limes` (kernel first) / six harness components + kernel fixture (`build/components/`, `build/fixtures/`) | host build / cargo / moon + wasm-tools |
| `just bindings` | regenerate `kernel/gen*` from the WIT + shim | wit-bindgen |
| `just moon-check` / `moon-test`; `moon-fmt`(+`-check`); `moon-info`(+`-check`/`-update`); `schemas`(+`-check`) | workspace check/test (six modules, per-module `preferred_target`); format; 20 tracked `.mbti` (`INTERFACES`, incl. `console/repo` and `console/durable`); forge schema constants — checks in `just check` | moon (+ git), node + C toolchain; python3 (uv on Windows) |
| `just moon-console` / `moon-console-musl` (aliases `console`/`console-musl`); `console-check`/`console-dev`/`console-test` | console native/static binary; console-only checks/tests | moon + C toolchain / static link |
| `just moon-console-smoke` / `moon-console-golden` | loopback smoke / 43-case golden harness (`run.sh --record-golden`, ADR 0024) | moon, curl, sh / C toolchain, python3 ≥ 3.10 (uv on Windows) |
| `just session-test`, `mcp-test`, `audit-test`, `provider-test`, `journal-test` | one crate/provider/journal suite | cargo (+ moon for gateway) |
| `just forge`, `forge-static`, `toolhost`, `toolhost-musl`, `image-toolhost`, `image-code-moonbit` | forge/toolhost binaries + builder/toolhost images | moon/C; cargo/musl; podman + network |
| `just tool-test`, `tool-loop-test`, `bridge-test` | tool artifact suite / closed-loop E2E / P2 bridge E2E (`tests/host_bridge_tests.sh`; both E2Es in `just check`) | gateway, mcp, console-dev, forge, toolhost, moon/moonrun; bridge also curl, python3 (uv on Windows) |
| `just ui` / `ui-check` / `ui-test` | build / type-check UI bundle; jsdom wire test | moon (JS), bun + jsdom@26.1.0 |
| `just gateway` / `gateway-musl`; `gateway-tls-test`, `gateway-test`, `gateway-ledger-test` | glibc/musl gateway builds; HTTPS smoke; gateway + ledger suites (TLS + ledger in `just check`) | moon + toolchain; python3 (uv on Windows), openssl, curl |
| `just host-musl`, `mcp-musl`, `audit-musl`; `image`, `image-toolbox`, `run-hardened` | static Linux binaries; Alpine / jj image; hardened container pair | rustup musl + musl-gcc; podman + all musl builds |
| `just console-image`, `console-image-k8s`, `console-images`; `console-container-test` | console images from one static build: `console-image` is the local slim `limes-console:dev` (no kubectl); `console-image-k8s` is the full `limes-console-k8s:dev` (with kubectl); `console-images` builds both; Docker smoke (`CONSOLE_BIN`/`CONSOLE_IMAGE`/`SESSION_IMAGE`; not in `just check`) | podman, `moon-console-musl`, `ui`; Docker daemon |
| `just host-agent`, `smoke-model` | one real session / one real-endpoint task (skips without key) | host build (+ key) / `LIMES_API_KEY` + `LIMES_MODEL` |
| `just edge-test`, `deploy-test`, `docs-check`, `check-imports`, `workspace-scan <dir>`, `opensandbox-poc` | edge suite / deploy parity / docs links+anchors+index+counts checks / five-import+zero-WASI gate / secret scan / OpenSandbox PoC | respective builds; docs+deploy in `just check`; PoC needs a runtime |

`just check` and the crate test targets are offline and key-free. The console's loopback smoke
and golden contract harness are not inside `just check`; CI and release run
`just moon-console-smoke` and `just moon-console-golden` (`console/tests/run.sh --golden`).
To run a session offline, use a scripted model:
`LIMES_MOCK=/tmp/mock.txt LIMES_AGENT_COMPONENT=$PWD/build/components/limes-agent.component.wasm limes run "..."`.

## Changing the WIT contract

The contract is `kernel/wit-agent/world.wit` (`kernel/wit/world.wit` for the pure kernel
fixture). Change it in this order:

1. edit the WIT;
2. `just bindings` — wit-bindgen regenerates `kernel/gen*`, then `scripts/gen-abi-shim.sh`
   re-applies the hand-written shims; `just kernel` builds the components. Output ordering is
   not stable between runs, so reorder-only churn in `kernel/gen*` is expected: validate, do
   not chase the diff;
3. update the guest (`kernel/agent/agent.mbt`, `kernel/src/`);
4. implement the host side in `crates/host/src/`;
5. extend the tests (`tests/host_tests.sh`, crate test modules) and run `just check`;
6. update the docs (`docs/architecture.md`, `docs/development.md`, README, and this map) and,
   if the shape changed, add an ADR update rather than rewriting an old ADR.

`just check-imports` is the gate: the shipped agent component must import **exactly the five
typed capabilities** — `work` (execution, including pattern/hang stops and streaming commands,
and background tasks), `control`, `memory`, `llm`, `state` (host-set bounds and the meter) —
and **zero WASI**. The expected list lives in that script. Adding an import is a security
decision, not plumbing: the list and the docs change together, deliberately. Streaming was
added inside `work` (`execute-stream`) without a sixth import. **There is no typed `tools`
import and none is planned:** it was rejected as not a clean design
([ADR 0029](docs/adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)); the
constrained `limes-mcp` bridge is the call path and the five imports are final. Do not add a
`tools` interface to the WIT.

The contract is versioned: `kernel/wit-agent/world.wit` is `package limes:agent@0.3.0`. A change
that moves or removes a method is a version bump, and every prebuilt harness component must be
rebuilt against the new world. `0.3.0` added `execute-until`'s pattern list + hang window and
`execute-stream` with `exec-event` (five imports, `exec-result` unchanged); a component built
for `0.2.0` cannot be loaded by a `0.3.0` host, and `0.1.0` was already refused by `0.2.0`.
The streaming change is [ADR 0027](docs/adr/0027-streaming-observations-implemented.md).

## Hard invariants — never break these

- **Five typed imports, no WASI in every agent component.** The deployment rests on the guest
  being unable to spawn processes, open sockets or read the key. A harness is a policy over
  the same loop, never an extra capability: `crates/host/` loads `LIMES_HARNESSES` components with
  the same linker, and `work.spawn(kind=agent)` must name one of them.
- **No typed `tools` import; the constrained `limes-mcp` bridge is the call path.** The sixth
  import was rejected as not a clean design ([ADR 0029](docs/adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)).
  Tool-first sessions (`shell: false`) permit only a `limes-mcp` invocation and reject
  metacharacters, arbitrary binaries and background shell work. Tool artifacts are served by
  `limes-toolhost` — locally a console-managed container from the dedicated image, or an
  external `LIMES_TOOLHOST_URL` override — and configured through the console's DB-managed MCP
  servers; the builder image (`limes:code-moonbit`) and `forge` grant (`LIMES_ALLOW_FORGE`,
  best-effort) are the build side. A model can now propose a tool explicitly through the
  console's `limes_control` MCP server (`tool.propose`, ADR 0033); this stays inside the same
  `limes-mcp` bridge, adds no import and never flips tool-first into a shell. Do not add a
  `tools` WIT interface or host MCP protocol implementation.
- **Model-proposed tools: explicit proposal, capability grants, and a DB-free toolhost
  managed locally by the console.** The model decides what to propose; the environment
  validates and the person grants/denies capabilities (pure-compute tools auto-activate only
  under explicit policy — `session` scope by default, `LIMES_TOOL_AUTO_GLOBAL=1` allows
  `shared`; the env name predates the person terminology and is unchanged). No
  auto-capture, capability-gap counter or implicit `reusable` flag; Phase 1 has no auto-deopt,
  executor routing, workspace tools, partial capability narrowing, `value_ref`/secret broker,
  multi-node or marketplace. Tool revoke is DB-first: the tool/grant revoke commits with its two
  outbox rows before `tools/active/<name>` is removed; removal problems stay failed facts
  repaired when a boundary/reconcile succeeds (stale-dir residual risk for a hot-reloading
  toolhost). The console remains the only `console.db` writer (schema v7:
  the v4 `tools`/`tool_builds`/`capability_grants`/append-only `control_events`, the ADR 0035
  registry tables, the v6 `console_audit.detail` and the v7 outbox); the toolhost reads the materialized `<home>/tools/active`
  directory (`serve --tools-dir`) and never touches the DB. `limes_control` and
  `limes_tool_*` are reserved; `x-limes-session-id` is sent only for the `limes_control`
  lease. Locally the console's socket launcher starts and reports the managed
  `limes-toolhost` container (`LIMES_TOOLHOST_IMAGE`, default `limes-toolhost:dev`) and
  serves active DB tools at `http://limes-toolhost:19876/mcp/<name>` while it runs;
  `LIMES_TOOLHOST_URL` is only an external override (mode `external`), and an unavailable
  managed toolhost leaves active DB tools unserved (`served:false`). The managed toolhost is
  **optional and lazy**: no container starts while `<home>/tools/active/` is empty; it starts
  at console startup only if active tools already exist, otherwise on first tool activation
  or `POST /api/toolhost/start`; a missing image is a soft failure. K8s toolhost management
  keeps its pre-v0.21 shape (out of scope this iteration). `LIMES_TOOL_PROPOSALS` (default on)
  gates `limes_control`; per-session catalogs live at `<home>/mcp/catalogs/<session>.json`;
  the manual `register`/manifest path remains for external MCP servers. The person
  **Proposals** view (v0.19.1) is a facts-and-capability UI over the same API
  (grant/reject/revoke only; no ranking, recommendation, auto-grant or automatic
  selection/injection); the person grants capability, not whether an abstraction is worth
  keeping. See [ADR 0033](docs/adr/0033-model-proposed-tool-sedimentation.md) and
  [ADR 0035](docs/adr/0035-person-console-registries-and-toolhost.md).
- **One root session per process; one human task is one agent boundary plus an optional
  sandbox.** No scheduler, no session multiplexer, no global budget shared across processes.
  Parallelism inside a task is the model's business. The invariant is that one host process
  owns one session directory and one root session — not that everything lives in one
  container: `local` (Tier 0) is one container, a deployment may add a sandbox
  container/Pod (`LIMES_SANDBOX=opensandbox`) or run the lightweight bwrap form, and a task
  never spans two hosts. Remote backends implement the `SandboxProvider` SPI; `LIMES_SANDBOX`
  accepts `local`, `auto` or `opensandbox` and anything else (including the removed `uds`) is
  a startup error.
- **The model owns `memory/transcript.json`** (the old `<session>/transcript.json` is a
  symlink kept for older readers). The host reads it fresh and writes back exactly what
  `memory.write` was given (atomic rename); it never re-serialises its own copy over the model's
  edits. It is memory, not evidence.
- **The provider key never enters the agent container.** It lives in the gateway sidecar, which
  runs no command and makes no decision.
- **Provider/MCP credentials: the console is the source and lease authority; the gateway holds
  only a memory lease; the agent never gets the key.** The console owns the `providers` and
  `mcp_servers` rows in `console.db` and the secret store under `LIMES_CONSOLE_SECRETS_DIR`
  (local `/config/secrets`, outside `$LIMES_HOME`; values in `<secrets_dir>/<sec_…>` `0600`,
  dir `0700`; DB/audit/catalogs carry only `credential_ref` ids). `console/core/provider.mbt`
  and `console/core/mcp.mbt` read a secret for the authenticated internal
  `POST /internal/provider/lease` and `/internal/mcp/lease` (`console/server/mcp_internal.mbt`),
  which return one provider's or server's lease to that session's gateway; the person-triggered
  MCP discovery in `console/server/mcp_discovery.mbt` also reads one stored MCP credential to
  add its auth header to the console's own bounded `initialize`/`tools/list` probe (never
  returned, logged or written). A lease-mode
  gateway (`LIMES_PROVIDER_LEASE=1`) starts without a provider key and keeps the leased key in
  memory; the legacy `LIMES_API_KEY`/`LIMES_GATEWAY_KEY_FILE` path remains only for console-less
  Compose/manual gateway deployments. No secret is written to `config.json`, `console.db`,
  audit, logs, argv, the agent env or session records. Only `console/launcher`,
  `console/src`, `console/core/provider.mbt`, `console/core/mcp.mbt` and
  `console/server/mcp_internal.mbt`/`registries.mbt`/`mcp_discovery.mbt`/`audit.mbt` may name a
  provider/secret key; the **console secret store is owned by `console/durable/secrets.mbt`**
  (wave 5: write/delete/read/health; writes only from the person-authenticated registry API;
  reads behind core's `SecretReadPort`, installed by the server, or the person-triggered
  discovery), and `console/core/secrets.mbt` keeps only pure id/port logic; the launcher writes
  no secret values; only
  `console/launcher` and `console/src` spawn a process (`console/session`/`console/db` name no
  key and spawn nothing). `scripts/check-console-security.sh` is the source gate in
  `just check`. `setup` creates `<config>/secrets` (0700) and writes no `provider.key`; a
  launched agent gets the home read-only, never the config or secret directory. P1b's **Git
  token** is a separate console-side secret
  (`LIMES_GIT_TOKEN`/`LIMES_GIT_TOKEN_FILE`/config-dir `git.token`): only
  `console/launcher/git.mbt` reads it, only into the `git` child env — never
  argv/logs/DB/sources/launch records/gateway/agent env, with redacted errors;
  `LIMES_GIT_TOKEN[_FILE]` is filtered from every session child env
  (`LIMES_GIT_USERNAME` defaults to `x-access-token`). The console token is
  generated at `start`, printed once and never persisted. **Kiri is root-equivalent**, but its
  profile passes `--user <LIMES_LAUNCHER_USER>` (verified on Kiri 0.3.3 with `1000:1000` and
  `0:0`; default stays `1000:1000`); its agents are downweighted, not trusted. A local launch
  creates the console's usage-ledger directory and mounts it read-write at `/audit` in the
  **gateway** container only (never the agent), with `LIMES_AUDIT_FILE=/audit/<basename>` on
  the gateway. On the containerized local path `start` fixes the console's
  `LIMES_AUDIT_FILE=/state/audit/usage.jsonl` (a host `LIMES_AUDIT_FILE` is ignored, keeping
  the ledger under the state root); a hand-run `serve`, legacy host-CLI launch or K8s honours
  its env's `LIMES_AUDIT_FILE`. Inside `LIMES_HOME` only `<home>/audit` and its subdirectories
  are allowed; the home itself, its ancestors and every other in-home location (`sessions`,
  `ephemeral`, `human`, `workspaces`, `audit2`, ...) are refused, while a directory outside
  the home is allowed. K8s keeps its own `/audit` volume. A root bootstrap on Linux runs the
  console container as `0:0` and chowns `sessions/<id>` and `ephemeral/<id>` to
  `LIMES_LAUNCHER_USER`, and the audit directory plus an existing regular ledger to image user
  `1000:1000`; a non-root bootstrap runs it as host `uid:gid` with the socket group and does no
  chown; a failed chown fails the start before any container runs.
- **The console server always runs in a container; single-host sessions go only through the
  socket launcher.** One source image (`Containerfile.console`): the local slim
  `limes-console:dev` (default, no `kubectl`) runs as the local console container, and the
  full `limes-console-k8s:dev` / published GHCR console image (with `kubectl`) runs as the
  K8s Deployment (`LIMES_LAUNCHER=k8s`); the local container is `LIMES_LAUNCHER=socket`, alias `kiri-socket`;
  `LIMES_LAUNCHER_PROFILE=kiri|docker|podman`). The console and every session's agent +
  gateway containers share `limes-console-net` (console alias `limes-console`); the gateway
  reaches the console at `http://limes-console:18991`; locally the console-managed
  `limes-toolhost` container is on that network (`http://limes-toolhost:19876/mcp`; on K8s it
  stays a separately applied Pod/Service, out of scope this iteration). `LIMES_LAUNCHER_HOST_HOME`
  is the daemon-visible state root and only workspaces under it are accepted. Soft stop for
  a socket session is Engine API `kill?signal=SIGUSR1` to the agent container (`limes` is
  PID 1); K8s stays 501; the legacy host-CLI `local` backend keeps `host.pid` + `SIGUSR1`.
  The host entry (`limes-console setup`/`start`/`down` on Linux, `tools/limes-launcher` on
  Windows/Kiri and macOS) only bootstraps the container and never serves the console. The legacy
  host-CLI launcher and host-run `serve` stay for compatibility and tests, not as a
  deployment shape. The console container is root-equivalent through the mounted socket and
  its token is in the container environment; there is no TLS in the console process.
- **The console is single-person.** One shared bearer token (`LIMES_CONSOLE_TOKEN`)
  authenticates every `/api/*` request (except the public `/api/health` probe);
  `LIMES_PERSON_LABEL` (default `person`; `LIMES_CONSOLE_TOKEN_USER` is removed) labels the
  person on owner, audit and gateway-ledger fields. There are no per-user identities, roles,
  alternate authentication modes, or administrator-only endpoints; owner fields are
  attribution, not access control, and every session under the console's home is visible to
  the token holder. Quotas (`LIMES_MAX_SESSIONS_PER_OWNER`, `LIMES_MAX_SPEND_USD_PER_OWNER`)
  apply to that person, and retention report/prune are available to the token holder.
  Registries and the secret store are person-managed through the authenticated API/UI; the
  model has no write path to any of them.
- **Session files: the remaining main store lives in `console/launcher`; `console/core` writes no files and production core does no filesystem I/O; `console/server` writes no files directly; `console/durable` writes derived MCP catalogs (via core's port), derived tool active dirs (`sync_active_tools`, wave 6), removes old `ephemeral/` copies, owns the console secret store (read/write/delete/health) and the tool artifact store (candidates/active), from wave 5; the server's DB writes are project rows (`/api/projects`), tool/build/grant/control-event rows (`/api/tool-proposals` and `/mcp`) and person registry rows (`/api/providers`, `/api/mcp-servers`, `/api/secrets`, `/api/skills`, `/api/toolhost`) plus outbox row transitions (`done`/`failed`/`attempts`; rows themselves are enqueued by `console/db` inside the fact's transaction) through `console/repo` → `console/db`; host file facts are host-owned; no host mounts.** Uploaded sources are staged under `<home>/uploads/` and materialized read-only under `workspaces/<session>/sources/` before launch; the session works in an ephemeral copy. Upload staging, source materialization, seed writes, snapshot blobs, repo clones, `project.md`, push staging and file-store helpers are written only by `console/launcher/files.mbt`, `human_files.mbt`, `artifact_manifest.mbt` and `git.mbt` under the state root; launch/audit/file-fact/human-file **metadata** rows only through `console/repo` → `console/db`. `console/server` streams upload bytes in and reads everything else out; its tool-plane artifact writes go through `console/durable/tools.mbt`, its console secret-store writes through `console/durable/secrets.mbt`, its skill/toolhost writes through `console/launcher/{skills,toolhost}.mbt`, and its DB rows through `console/repo`; no extra write allow-list exception and no *guest* import. Secret values are owned only by `console/durable/secrets.mbt` (wave 5; person registry writes, core-port reads; never DB/audit/logs/argv/catalog); tool candidates are authoritative artifact bytes and `tools/active` is a derived outbox-backed projection (`sync_tool_active`, wave 6) synced by `console/durable/tools.mbt` from DB active tools + candidates at activation/revoke/startup/reconciler boundaries (the model cannot write them; the toolhost reads `active/` read-only; last-good preserved on per-tool failure; candidates never deleted; startup sync runs before the existing lazy toolhost rule). **Host file facts** = `file_sessions`/`sources`/`artifacts` rows in `console.db` plus snapshot blobs under `<home>/files/<session>/artifacts/`, outside the agent-writable `sessions/<session>/` record: on the local socket path the agent's `/state` bind is read-only (it can read them, not modify them); on K8s both are on the console's own `/state` PVC, not the shared claim, so the Pod does not see them. **Human files** (P1a) are a separate data class: `human_files` rows in `console.db` and bytes at `<home>/human/<session>/files/<relpath>` on the human channel (dirs `0755`, files `0644` so an agent running as a different uid under the root bootstrap can read them; read-only `/human/files/<relpath>` in the agent; K8s human claim `limes-human-channels`; not private/secret), written only by the console's attach for a running session — no overwrite/delete, no auto message, never a source. **Declared artifacts** come from the model-written optional `outputs/artifacts.json` manifest (model-authored input, tolerant parse, malformed entries skipped and the manifest itself never an artifact; snapshot rows/bytes host-owned); `record_artifact` is a manifest, not an MCP tool or capability. **P1b repository sources** clone one repo into the seed root (`workspaces/<session>/` incl. `.git`; `.git` copied to the work copy and excluded from `workspace.diff`) and save one `sources` Git row (`url`/`ref`/40-hex `commit`) with `file_sessions.mode="repo"` (`git` is a console-image control-plane dependency, never in the agent/toolhost; clone/push run in `console/launcher/git.mbt`); **Projects** are person-authored `projects` rows and `project.md` on the human channel (not prompt-injected, not a DB blob); export is the `workspace.diff` attachment, and push is a person action (`HEAD:refs/heads/<branch>`, default `limes/<session>`, no force) from the ephemeral work copy — never the seed, diff or source row. No SSH, PR/`gh`, force push, zip bundle or live project checkout in P1b. Session records remain model-writable as before (the existing `meta.json`/`exec.jsonl` caveat). File sessions require `allow_shell: true`, granted by **explicit consent** (the person ticks **Run commands**; attaching files never ticks it and Create is blocked until they do; the API still refuses tool-first + sources), and the launcher grant is `fsRead: true`, `fsWrite = allow_shell`; sources are fixed at creation and never injected into the model's prompt (Freehand — the agent reads them only through `work.execute`). Preview policy is safe by construction: UTF-8 text as `text/plain; charset=utf-8` and raster images only; HTML/SVG as source text; everything else download-only with `Content-Disposition: attachment` and `nosniff`; no token in URLs, no symlink following, normalized workspace-relative paths. K8s file sources need the shared claim (`LIMES_LAUNCHER_STATE_PVC`; console `/state/workspaces` + `/state/ephemeral`; Pod `/work` from `workspaces/<session>`), and `GET /api/host` reports `{"files": <bool>, "host_bridge": null}` on K8s/remote — no host mounts and no live sync. The durable retention sweep prunes only `ephemeral/`; outbox rows live in `console.db` (schema v7), never in files, and the reconciler writes only derived MCP catalogs (via core's sink) and derived tool active dirs (via durable sync) — never facts, grants, toolhost, sessions or other files; `DELETE` keeps the files (including human files and repo seeds) and DB rows; the 25 audit actions are the eleven session/file actions (launch/stop/message/attach/artifact_pin/artifact_download/`human_file`/`git_push`/`project_create`/`project_update`/`project_delete`) plus the fourteen person registry actions (`provider_create`/`update`/`delete`, `mcp_server_create`/`update`/`delete`, `skill_import`/`update`/`delete`, `secret_set`/`delete`, `toolhost_start`/`stop`/`restart`) ([ADR 0031](docs/adr/0031-session-file-io-sources-workspace-artifacts.md), [ADR 0035](docs/adr/0035-person-console-registries-and-toolhost.md)).
- **Local host bridge (P2): local-only, person-picked, browser-orchestrated; the console stays read-only/no-spawn and never learns a host path.** ([ADR 0034](docs/adr/0034-local-host-bridge.md).) The bridge is a loopback HTTP service started by the **local host entry only** (`limes-console start`/`down` on Linux, `tools/limes-launcher up`/`down` on Windows/Kiri and macOS; `bridge` is the host-owned subcommand/child); K8s, remote consoles and `serve` without bridge env report `host_bridge: null`, and there is no K8s bridge manifest/Service/volume/new env. The bridge token/URL reach the console container only as `LIMES_HOST_BRIDGE_URL`/`_TOKEN` and are exposed only by authenticated `GET /api/host` as `host_bridge: {"url","token"}` — never in `/api/health`, `/api/tools`, errors, audit, DB rows, launch records, session env, URLs or logs; `console/server`/`core`/`session`/`db` never import an HTTP client for the bridge and never spawn it. **The browser calls the bridge directly**; the bridge never accepts a path from the browser (`POST /grants` refuses `path`/`root`/`folder`): **only the host-owned native picker** creates an opaque grant (Linux `zenity`/`kdialog`, Windows PowerShell `FolderBrowserDialog`, macOS `osascript`, or `--picker`/`LIMES_HOST_BRIDGE_PICKER`; `503` no picker, `409` one at a time). Snapshot walk skips VCS/build dirs and **secret patterns with no override**, never follows symlinks, lists skipped entries and enforces `LIMES_HOST_BRIDGE_MAX_FILES`/`_MAX_BYTES`/`_MAX_FILE_BYTES` (200 / 128 MiB / 32 MiB; `413` before a grant); manifest reads re-verify size/SHA-256 (`409` when changed since snapshot). Save-to-folder `plan`s, requires explicit confirmation for overwrites and changed-since-snapshot (a bridge-session snapshot-root fact only), preserves relative paths and refuses symlink/traversal targets. **Grants are in memory (max 64, oldest evicted); no folder path, grant or token enters `console.db`, audit or logs; `<home>/host-bridge.json` (`0600`) holds only `{pid,url,origins,started_at}`.** the bridge adds no migration and no new audit action (`console.db` is schema v7 since ADR 0037 wave 4; v6 audit detail since ADR 0036; v5 registries since ADR 0035): snapshot uploads use the existing `attach` audit on create, artifact downloads use `artifact_download`, and bridge export writes are host-side and **not** console audit rows. Freehand: the host picker and local folder snapshot are a **person** action; no model tool, prompt, policy, auto-upload/auto-export/auto-overwrite or model-visible folder path/skipped secret/destination; **no host mounts, no live sync, no mid-session source change, no arbitrary path, no secret-include override, no Git via bridge, no zip, no persisted grants, no Windows CI picker test** ([limitations](docs/limitations.md#local-host-bridge-p2)).
- **Control-plane DB: SQLite WAL `console.db` is host-owned, single-replica, and local-FS only (ADR 0032 Phase 1; schema v7, ADR 0037 wave 4; v6 audit detail ADR 0036; v5 since ADR 0035); on macOS it lives in the `limes-console-state` Docker volume, and on Windows/Kiri in the WSL-ext4 state root (DrvFs refused).** Launches, `request_id` idempotency, quota/retention inputs, console audit, file-facts/human-file metadata, the person registries and the outbox live in `<home>/console.db` (`launches`/`console_audit` append-only triggers; `file_sessions` (`files`/`empty`/`repo`), `sources` (uploads or one Git row with `url`/`ref`/`commit`), `human_files`, `artifacts`, `projects`; tool sedimentation's `tools`, `tool_builds`, `capability_grants`, `control_events` (append-only; separate from the 25 `console_audit` actions); ADR 0035's `providers`, `provider_sessions`, `mcp_servers`, `mcp_server_sessions`, `skills`, `secrets` (metadata + fingerprint only, never the value) and singleton `toolhost`; the schema-v7 **`outbox`** (`id`, `created_at`, `fact_kind`, `fact_id`, `action`, `target`, `attempts`, `status` ∈ `pending`/`done`/`failed`, bounded `last_error`, fixed `detail_json`; `(status,id)` index; no secret/credential/value; rows never pruned yet); `meta`; `user_version=7`; `artifacts.from` ∈ `outputs`/`pinned`/`declared`). `console/db` is the only package that calls SQLite, through `moonbit-community/sqlite3@0.2.5` (SQLite 3.49.1, native+wasm, Apache-2.0; transitive `moonbitlang/async`, declared 0.22.7 and resolved 0.22.11); the only DB writers are `console/db` (plus its one-time legacy importer and the same-transaction outbox enqueue) and `console/repo` (ADR 0037 Phase 3 domain records + persistence use cases + outbox read/mark), called by `console/server` and `console/launcher` (**0** direct `@db`; was 131/28) for project rows (`/api/projects`), tool/build/grant/control-event rows (`/mcp`, `/api/tool-proposals`), registry rows (`/api/providers`, `/api/mcp-servers`, `/api/secrets`, `/api/skills`, `/api/toolhost`), the provider/MCP/active-tool record loads, the outbox facts/transitions, and the repository-backed audit sink (`repo.audit_sink()` → `@core.ConsoleAuditSink`); `@db`/`limes/console/db` appear only in `console/db` and `console/repo` (server/launcher manifests keep `console/db` only in `for "wbtest"` blocks); **`console/core` production code does not import `console/db`** (`scripts/check-console-layers.sh` gates the SQLite/core/@db rules, core's no-`@fs` rule and the server/launcher `@db` ceilings at **0/0**; 7 `ok` lines, **94 production files / 8 manifests**); core writes no files; the server writes no files directly (tool artifact files and manifest validation are in `console/durable/tools.mbt`; secret values and secret-store read/health in `console/durable/secrets.mbt`; skills by `console/launcher/skills.mbt`; retention sweep and derived MCP catalogs by `console/durable/{retention,mcp_catalog}.mbt`; toolhost lifecycle by `console/launcher/toolhost.mbt`); the toolhost reads `<home>/tools/active` and its own `<home>/tools/state/idempotency.json` (managed container: `/state`), writes only that state, and never reads or writes `console.db`; with the community client there is no vendored SQLite C source to exclude, and `console/db/*` is still allow-listed for the `.imported` renames. The DB is `0600` under `<home>`, host-owned/outside the agent, and on K8s on the console's own `/state` PVC (not the shared claim). WAL must be verified on open with a clear error (no fallback); `synchronous=FULL`, `foreign_keys=ON`, `busy_timeout=5000`, `wal_autocheckpoint=1000`; no NFS/SMB/RWX; Windows/Kiri state root on a WSL ext4/Kiri volume (not DrvFs). One console replica; K8s single-node in Phase 1 (multi-node/HA is Phase 3 Postgres). A v1–v6 DB migrates to v7 on open inside one `BEGIN IMMEDIATE` transaction with rows/triggers preserved (v2 adds `human_files`/`artifacts.from='declared'`; v3 adds Git columns, `mode='repo'` and `projects`; v4 adds `tools`, `tool_builds`, `capability_grants` and `control_events`; v5 adds the seven ADR 0035 registry tables, empty — there is no v4 file-registry import — and rebuilds `capability_grants` so `grant_kind` is `auto|person` with legacy `operator` rows rewritten; v6 adds `console_audit.detail` (ADR 0036; existing rows `''`, append-only triggers kept) and `GET,HEAD /api/audit` reads it; v7 adds the `outbox` table/index (ADR 0037 wave 4; existing rows/triggers preserved; `POST /api/outbox/reconcile` and `GET,HEAD /api/outbox` operate on it)); a fresh DB ends at v7; an older console refuses a newer DB (no downgrade), so keep a pre-upgrade backup if the old binary may be needed. Legacy `launches.jsonl`, `console-audit.jsonl` and `files/<session>/{sources,artifacts}.json` are imported once and renamed `.imported`; new sessions never write them, and the importer still imports only `outputs`/`pinned` rows. Session records, `audit/usage.jsonl`, transcript, the human channel (`inbox.jsonl`, human files, `project.md`), repo seeds (`.git`), pushed remote branches, MCP catalogs, config/keys (`git.token`), the secret store and skill bytes under `<home>/skills/` and tool artifact bytes under `<home>/tools/` stay files; tool/build/grant/control-event and registry rows are in the DB (v7), and outbox rows are DB-only (backed up/restored with `console.db`; not separate files); `human_files` rows and human-channel bytes must be backed up/restored together, `projects`/Git/registry rows and tool records are in the DB, and `git.token`/remote branches/secret-store values are separate; `session.db`/`usage.db` are Phase 2 and Postgres is Phase 3 ([ADR 0032](docs/adr/0032-sqlite-wal-control-plane-store.md), [ADR 0035](docs/adr/0035-person-console-registries-and-toolhost.md), [ADR 0037](docs/adr/0037-durable-and-sqlite-layers.md)).
- **Spend evidence is the gateway's hash-chained `usage.jsonl`**, outside the sandbox's reach.
  `meta.json` is a display convenience; the transcript is the model's draft.
- **The host decides nothing about the task.** No per-command approval, fixed command timeout
  or task policy in the gateway; refusals belong in the environment (no credential, no route, a
  throwaway workspace). The model sets `timeout_s` within the environment's 1–86400 bound; 120
  is only the default when it omits the field. No host-side or loop compactor rewrites the
  model's memory: on a provider context overflow the guest retries once with a bounded request
  view, leaves the transcript unchanged and adds a factual note; the model edits its own memory.
  If the bounded request overflows too, the run ends with the typed error (memory kept, no third
  attempt) ([architecture — Freehand check (agent loop)](docs/architecture.md#freehand-check-agent-loop)).
- **The exec record (`exec.jsonl`) is the host's word, not proof against a hostile model.**
- **Freehand: the model decides the task; the environment supplies facts and bounds.** No
  planner, memory compactor (loop or host), per-command approval, hidden prompt policy, automatic capture of model
  behaviour (for example "this command worked, make it a tool"), or auto-curated
  source/tool choice. Host records are host-owned facts; model-visible feedback (errors,
  limits, capability denials, validation results) is fact, not task policy. Every new
  capability, route, UI control, tool-plane change or ADR carries a **Freehand check** in
  its design/PR: what stays with the model, what the environment enforces, what is a fact
  versus policy, and what the model can see; a proposal that cannot state this is not
  ready. The durable file-I/O rules are in
  [ADR 0031](docs/adr/0031-session-file-io-sources-workspace-artifacts.md#freehand-check); the
  agent shell contract's model/environment split is in
  [architecture — Agent shell contract](docs/architecture.md#agent-shell-contract).

## Tests

- **Suites and conventions.** Shell suites are `tests/<area>_tests.sh`, run through `just`
  (`just check` runs them; never `sh tests/x.sh`), use `ok`/`bad`/`check`, count failures and
  exit non-zero; `tests/tmp.sh`/`tests/ports.sh` give temp dirs/free ports. A new suite must be
  wired into the `check` recipe in the justfile (the lead owns it — ask, don't edit it).
  Everything is offline and deterministic (`LIMES_MOCK`, `tests/mock_*.py`, fixtures from
  `just kernel`); `just smoke-model` is the only real-key path — never make a test require one.
- **Gates and placement.** `just check` = MoonBit check/tests + fmt/info/schemas checks;
  offline shell suites (deploy, bwrap, gateway TLS, tool-loop, bridge, …); Rust crate/unit
  tests; `check-imports`, `check-console-security`, **`check-console-layers`** (ADR 0037 layer
  gate), `check-names`, `check-docs`, `check-deploy-state`. **Not in `just check`:** `moon-console-smoke` + `moon-console-golden`
  (43-case candidate-only golden harness; CI `test` + release `verify`; new cases via `run.sh
  --record-golden`, ADR 0024; stays 43), `ui-test` (jsdom wire; CI `ui` + release `artifacts`),
  `edge-test` and Node launcher `bun test tools/limes-launcher/test` (151 tests: 151 pass on POSIX; 138 pass +
  13 POSIX-only skips on Windows; CI `test` + release `integration` run `node --test`), `console-container-test` (Docker/CI-only; CI `packaging` + release
  `publish`; `REQUIRE=1`; skips without Docker; `tests/console_container_tests.sh` covers the
  containerized console, ADR 0031 files and P2 `host_bridge`; `:dev`/`:release`),
  `opensandbox-poc`. `moon-console-smoke` checks fail-closed startup, port 0, auth-before-404,
  static/traversal, 64 KiB body and SIGTERM drain.
- **CI/release job map** ([docs/development.md](docs/development.md#ci-and-release-workflows),
  [docs/verification.md](docs/verification.md)). **Tags run only `release.yml`.** `ci.yml`
  (main/PR/dispatch): `test` (build, `just bindings`, MoonBit checks/tests, console smoke +
  golden, full `just check`, edge, Node launcher, `check-imports`); `ui` (Bun + jsdom 26.1.0 setup,
  `ui-check`, `ui`, `ui-test`); `integration` (`just kernel`, `cargo test --release -p limes --test concurrency`,
  `--test provider_conformance`, `shared-key: test`); `packaging` (toolhost/builder image
  smokes, `limes:dev` + both console images via `just console-images`, local-slim/full checks,
  `just console-container-test` with `LIMES_TOOLHOST_IMAGE=limes-toolhost:dev`).
  `release.yml` (main, `v*` tags, dispatch; `push` input): `verify` (full `just check` +
  bwrap, console smoke + golden, toolhost image build + fixture-tool smoke), `artifacts` (Rust
  musl incl. `limes-toolhost-musl` + MoonBit chain incl. static console + UI, Bun + jsdom 26.1.0 setup
  and `just ui-test`, uploads `image-artifacts`), `integration` (Rust concurrency/provider, edge, Node launcher),
  `publish` (`needs` first three; rebuilds `:release` images and the toolhost image, smokes +
  `console-container-test`, pushes/attests runtime, console and toolhost images). Nothing
  publishes until the first three pass. Main pushes publish `edge`/`sha-*`; `v*` tags publish
  version/major.minor/latest/sha (`latest`/major.minor only for stable tags). The
  `limes:code-moonbit` builder image, the slim console variant and `just bindings` are main/PR CI only; a tag
  relies on main CI at the same commit. Branch/tag-protection contexts change (`ci` no longer runs on tags). Dispatch:
  `gh workflow run ci.yml --ref <branch>`, `gh workflow run release.yml --ref <branch> -f
  push=false`, `gh run list`/`gh run watch`.
- **Coverage** ([docs/verification.md](docs/verification.md) has per-suite detail; suites
  print their own counts). Shell/Rust/MoonBit suites cover loop/ABI/stops/streaming, host tasks,
  harnesses, capabilities, CLI/HTTP/model, hygiene, deploy, bwrap, gateway ledger/TLS, tool
  loop, bridge, readers and the console contract. Tool plane:
  `tests/tool_artifact_tests.sh` (`just tool-test`) + `tests/tool_loop_tests.sh` (`just
  tool-loop-test`, in `just check`; manual + Phase 1 model-proposed flow); toolhost/console/
  gateway tests cover `--tools-dir`, `/mcp`, `/api/tool-proposals`, catalogs, reserved names
  and `session_header`. ADR 0035: `tests/provider_lease_tests.sh`, `tests/mcp_console_tests.sh`
  and `tests/tool_loop_tests.sh` cover DB providers/MCP servers, write-only secrets, Git skill
  import and the managed toolhost status; `console/db`/`console/server` registry tests cover DB
  registry operations (schema v7; v6 audit detail and v7 outbox); `tests/mcp_console_tests.sh` covers explicit MCP discovery
  (`initialize` → `notifications/initialized` → `tools/list`, auth/session/protocol headers,
  pagination, SSE, JSON-RPC/401/no-credential/404 failures, disabled-server discovery, catalog
  refresh and audit); UI wire tests cover Providers/MCP/Skills/Toolhost/Secrets/Retention,
  Discover tools, the session provider control and the shared fine-grained components. UI/CSS: js +
  `ui/test/wire.test.mjs` cover **Proposals**, the ADR 0035 registry views and the Luna CSS
  migration (base 1,831 B; one `#luna-css`; atoms per view, marker+atom classes, one sheet
  across view switching, no runtime-injected legacy style, P2 panels) — **111** js tests /
  **1,593** wire assertions (1,297 from v0.20.0 + 172 registry + 13 registry in-place/edit-switch
  + 12 Proposals/Tools + 13 Files/Projects + 12 session-shell + 43 Secrets/Retention/provider-gap
  + 7 disabled-provider/retry/artifact + 3 New-form provider assertions + 4 MCP Discover tools
  + 4 Proposals badge/served + 3 secret-health + 7 skills lifecycle + 2 in-view Proposals
  served-refresh + 1 skills delete-while-editing assertion + 2 Windows-safe skill-symlink tests
  split into their own `#cfg(not(platform="windows"))` cases). Console package tests total **560** (src 98, server **104**, core 66,
  launcher **148**, session 41, db **58**, repo **3**, durable **42**); gateway 54, forge 8; Node **151** tests (Bun; 151 pass on POSIX, 138 pass + 13 POSIX-only skips on Windows; CI runs `node --test`);
  `tests/host_bridge_tests.sh`
  (`just bridge-test`, **382** checks) drives the Linux bridge with `LIMES_HOST_BRIDGE_PICKER`;
  container smoke covers the lifecycle and `null` (**817** container assertions; Docker/CI-only,
  not in `just check`); no Windows or macOS CI runner. Files/DB: packages +
  container smoke cover store, host-owned layout, P1a human files, declared manifest, shell
  consent, P1b Git/Projects/patch/push, 25 audit actions (schema-v6 `detail` + `/api/audit`),
  schema v1–v7, WAL, migrations (v4→v5 creates the registry tables empty; no registry import;
  v5→v6 adds `console_audit.detail`; v6→v7 adds the outbox table/index and preserves rows),
  legacy import and DB-backed golden/rollback; golden stays 43. **Storage layers (ADR 0037):** `tests/journal_tests.sh`
  covers `--resume <task>` (briefing + new task, unknowns stay unknown, no recommendation
  words) and the no-journal legacy case (new task runs with an explicit fact; bare `--resume`
  errors); `console/core` tests cover the audit-sink port/domain records/in-memory and no-sink
  paths; `console/server/audit_sink_wbtest.mbt` covers the SQLite sink rows/detail/nested-home/
  idempotent-install/failure (append-only triggers stay in `console/db` tests);
  Agent-bash basics are pinned in `tests/host_tests.sh` (stdin EOF on plain exec and batch,
  partial output + deadline marker on plain and batch timeouts, a shell task's `workdir`
  creation/run and `$LIMES_WORKDIR` parity for plain exec and tasks,
  escaping/absolute-outside/`..`/symlink workdirs rejected for shell and agent tasks with no
  side effects, unsupported fields rejected with typed reasons and no command run, a
  timed-out task's log partial output + deadline marker, `task all` naming a finished shell
  log once, the `$LIMES_SESSION_DIR/...` task-log path being readable from the model's own
  shell, and a `background:true` exec with `stop_on` being rejected rather than silently
  dropping it),
  `local_sandbox_tests.sh` (a bwrap task workdir runs in its subdirectory without exposing
  the session root, and an escaping task workdir is rejected), the Rust `agent_host` unit
  tests (`plain_exec_deadline_timeout_keeps_partial_output`, `command_env`/`LIMES_WORKDIR`),
  bwrap unit tests (workdir-inside-session and symlink refusal), the kernel prompt contract
  test in `kernel/src/prompt_test.mbt`, and protocol tests in `kernel/src/protocol_test.mbt`;
  `console/launcher` tests cover continuation argv + K8s resume refusal and the managed
  toolhost state bind/env/user/keep-id/reuse (launcher tests 148: ten secret/tool tests moved
  to durable in wave 5; two Windows-safe skill-symlink tests split out); `console/durable` tests
  (42) cover hash vectors, chain/checkpoint states, the event bound, read-only non-mutation,
  no policy words and traversal-safe ids, plus the file adapters: retention (6), usage-ledger
  read (3), MCP catalog sink (3), secret store (6: read/health 2 + write/delete 4), tool
  artifact validation/store + wave-6 candidate read/sync (11; moved from launcher with the
  module +5, including the candidate-name mismatch test); `console/core` tests (66) cover the
  audit/catalog/secret-read ports and pure quota sum/id validation with no filesystem I/O in
  production; `console/server/durable_facts_wbtest.mbt` (2) covers the GET-only
  journal route (405 `Allow: GET`, 401 before 404/405, 400 malformed ids, same 404 as
  `/events`, launch-only `available:false`, six-key shape, no audit/write/token); the
  repository layer now has its own tests (`console/repo/outbox_wbtest.mbt`, 3) and is also
  covered through the existing server/launcher/db tests; **wave 4 outbox/reconciler**:
  `console/db/outbox_wbtest.mbt` (9) covers fresh v7, v6→v7 migration preserving rows, all six
  same-transaction enqueue sites, rollback both ways (outbox-insert failure rolls the fact
  back; failed/missing mutations enqueue nothing), filters/order/limits/counts and
  mark/attempts/bounded `last_error`; `console/repo/outbox_wbtest.mbt` (3) covers the
  repository read/mark/count mapping over real DB mutations and wave-6 two-row activate/revoke
  per-action marks; `console/server/outbox_wbtest.mbt` (13) covers exact routes/`Allow`/
  auth-before-404/405, GET/POST validation, explicit-boundary marking + deleted-catalog repair,
  forced catalog write failure then reconcile repair, bounded/idempotent batches, unchanged
  MCP/tool/audit/toolhost facts, a restart test where the startup explicit boundary resolves a
  failed refresh row, plus wave-6 active-dir tests: activation/revoke both rows done, forced
  active-dir sync failure after DB commit then reconcile repair, startup resolves a failed sync
  row, startup removes orphan entries with baseline unchanged, startup recreates a missing
  active dir, and both projections in one reconcile batch; `console/db` outbox tests (10) add
  selective two-row rollback; `console/server/tool_control_wbtest.mbt` (9) adds operator grant
  candidate read/verification through durable plus the P1 concurrency tests: a concurrent
  double grant serializes to one 200 / one 409 with the active dir + rows consistent, and a
  failed grant rolls back through DB-derived sync, repairing another active tool and removing
  the pending/stale orphans; and
  `scripts/check-console-layers.sh` (in `just check`, 7 `ok` lines, **94 production files / 8
  manifests**) confines `@db` to `console/db` + `console/repo`, holds the server/launcher
  `@db` ceilings at **0/0** (was 131/28), and rejects `@fs` in production core; the security
  gate scans `@fs.`/`@afs.` writes and allows durable writes only in
  `console/durable/{retention,mcp_catalog,secrets,tools}.mbt`.
  Limits/routes: [docs/local-first.md](docs/local-first.md#files-and-outputs).
- **Two readers and MoonBit gates.** `crates/session` and `console/session` both assert
  `tests/fixtures/sessions/` (one dir per case + golden record), so drift fails `just check`;
  regenerate goldens only after deciding which reader is right (ADR 0023). MoonBit tests live
  in `*_test.mbt`/`*_wbtest.mbt`; the six modules declare `preferred_target` (`kernel` wasm,
  `gateway` native, `ui` js, `console` native with eight packages, `edge` native optional,
  `forge` native); root `moon.work` names all six, so one `moon test` runs every backend.
  `just check` runs moon-check/test first. A fresh checkout needs network once for UI pre-1.0
  deps + a C toolchain for the gateway; gateway has 54 tests in `gateway/src/*_wbtest.mbt`;
  `gateway/tests/tls_smoke.sh` catches the TLS dlopen mismatch. Console package tests run in
  `just moon-test`/`console-test`; outer contract is the 43-case harness
  (`console/tests/README.md`), smoke and source gate; socket-launcher tests cover Engine-API
  argv, profiles, SIGUSR1 and bootstrap rules. `moon-fmt-check` gates formatting (excluded:
  `kernel/gen*`, `kernel/async-core`, `kernel/interface`, `kernel/world`); 20 tracked
  `pkg.generated.mbti` files are gated by `moon-info-check`, refreshed with `moon-info-update`;
  `just ui-test` runs in CI `ui` + release `artifacts`, not `just check`.

## Documentation

- Docs are indexed in README's **Documentation** tables (one compact map, grouped); a new
  `docs/*.md` page needs a row there (`docs/adr/` is exempt: the ADR row is enough). Release
  notes live in `docs/releases/vX.Y.Z.md`; current tag is [v0.21.2](docs/releases/v0.21.2.md)
  (MCP Discover tools; post-release-on-main section for schema v6 audit detail/API, K8s secret store,
  Proposals badge/refresh and secret health, skills enable/disable/update and import/delete
  atomicity, and storage layers — ADR 0037 console continuation via host `--resume`, managed
  toolhost durable state, core off `console/db` + layer gate, wave 2 `console/durable` read
  model + `GET /api/sessions/{id}/journal`, the `console/repo` repository layer, wave 3 core
  filesystem closure and wave 4 schema-v7 outbox + MCP-catalog reconciler;
  [v0.21.1](docs/releases/v0.21.1.md)
  is the closure/patch release and [v0.21.0](docs/releases/v0.21.0.md) the feature release),
  earlier notes in
  `docs/releases/` (v0.18.0–v0.20.0), linked from README and
  [docs/roadmap.md](docs/roadmap.md).
- **Canonical docs**: [docs/local-first.md](docs/local-first.md) (person guide:
  setup/start/down, `serve`, config/secrets, Providers/MCP/Skills/Toolhost/Secrets/Retention,
  socket, mounts,
  limits;
  [files/outputs](docs/local-first.md#files-and-outputs);
  [P2 host bridge](docs/local-first.md#the-local-host-bridge-p2-open-a-folder--save-to-folder);
  [SQLite](docs/local-first.md#console-state-store-sqlite-wal));
  [docs/operations.md](docs/operations.md) is day-2 operation (state layout,
  [files/outputs](docs/operations.md#session-files-and-outputs),
  [host bridge](docs/operations.md#local-host-bridge),
  [SQLite](docs/operations.md#console-state-store-sqlite-wal),
  [tool loop](docs/operations.md#the-wasm-tool-loop-build-serve-register-call), env);
  [docs/architecture.md](docs/architecture.md) has the four boundaries, write ownership,
  trust domains and
  [storage layers](docs/architecture.md#storage-layers-durable-facts-and-the-sqlite-control-plane);
  [docs/mcp.md](docs/mcp.md) the tool loop and
  [model-proposed tools](docs/mcp.md#model-proposed-tools-adr-0033-phase-1);
  [docs/verification.md](docs/verification.md) suite coverage; [docs/development.md](docs/development.md)
  build loop, layout, UI/CSS and [CI/release](docs/development.md#ci-and-release-workflows);
  [docs/limitations.md](docs/limitations.md) what is unsolved (incl.
  [P2 limits](docs/limitations.md#local-host-bridge-p2)); [docs/roadmap.md](docs/roadmap.md)
  what is next and refused. Pieces: [k8s/README.md](k8s/README.md) (claims, mounts,
  backup, toolhost), [tools/limes-launcher/README.md](tools/limes-launcher/README.md) (Windows/Kiri
  and macOS entry, state file, pickers, env parity), [archive/README.md](archive/README.md) (parked
  Kiri/K3s channel and legacy host-CLI docs), [console/README.md](console/README.md),
  [console/tests/README.md](console/tests/README.md), [console/src/cli.mbt](console/src/cli.mbt),
  [gateway/README.md](gateway/README.md), [ui/README.md](ui/README.md).
- **ADRs** live in `docs/adr/NNNN-slug.md`, carry `Status:` and `Date:` lines, and record a
  decision at a date: do not rewrite their history or renumber them — add an update block or a
  new ADR. Key ones: [0010](docs/adr/0010-moonbit-console.md),
  [0011](docs/adr/0011-single-operator-console.md),
  [0012](docs/adr/0012-kiri-socket-first.md),
  [0030](docs/adr/0030-containerized-console-and-socket-launcher.md),
  [0031](docs/adr/0031-session-file-io-sources-workspace-artifacts.md),
  [0032](docs/adr/0032-sqlite-wal-control-plane-store.md),
  [0033](docs/adr/0033-model-proposed-tool-sedimentation.md),
  [0034](docs/adr/0034-local-host-bridge.md) P2 host bridge,
  [0035](docs/adr/0035-person-console-registries-and-toolhost.md) person-managed registries,
  secrets, skills and console-managed toolhost (the 35th ADR; 0031 carries the P2 update
  block), [0036](docs/adr/0036-console-audit-detail.md) console audit detail/read API
  (schema v6 detail), and [0037](docs/adr/0037-durable-and-sqlite-layers.md) durable/SQLite
  storage layers, one-writer-per-fact ownership, Freehand guardrails and phases (Phase 1
  implemented; wave 2 implemented the read-only `console/durable` model + journal route and the
  `console/repo` layer with 0/0 `@db`; wave 3 made production `console/core` filesystem-free
  (audit/catalog/secret-read ports; durable retention/catalog/usage-ledger/secret-read
  adapters); wave 4 added schema v7 outbox + MCP-catalog reconciler first slice; wave 5 moved
  the secret store + tool artifact store to durable; wave 6 added the tool active-dir outbox
  projection (`sync_tool_active`), DB-first revoke and startup sync; remaining main file-store
  extraction + journal UI, tool validation placement, other projections' outbox rows/pruning/UI,
  the Postgres seam + target ports for the remaining file stores, and the rest of Phase 4
  pending).
- **Counts/version gated.** `just docs-check` (`scripts/check-docs.sh` + `check-doc-anchors.py`,
  never modify) checks relative links and heading anchors across README, AGENTS, docs and
  every component/release README (GitHub slug rules; missing targets and `#fragment`s),
  every `docs/*.md` linked from README, ADR `Status:`/`Date:`,
  README version vs `crates/host/Cargo.toml` + `kernel/src/protocol.mbt`, aggregate counts
  (`EXPECTED_CHECKS=1979`, `EXPECTED_MOON_TESTS=850`, no leftover `%%MOON_TESTS%%`) and
  "session record cannot be rewritten" wording. Do not sprinkle counts: the aggregate
  `just check` total is published only in README, `docs/verification.md` and `EXPECTED_CHECKS`;
  the MoonBit total in README and `EXPECTED_MOON_TESTS`; per-suite counts stay out of prose
  (suites print their own `ok` lines). Re-measure and bump README, `docs/verification.md` and
  both `EXPECTED_*` constants together when tests change. README's version must match the crate
  and component version lines. Current v0.21.2: **1979** shell checks, **266** Rust tests,
  **850** MoonBit tests (wasm **117** / js **111** / native **622**; console **560** = src 98,
  server **104**, core 66, launcher **148**, session 41, db **58**, repo **3**, durable **42**; gateway 54; forge 8), **111** UI js
  tests, **1,593** wire assertions, **151** Node bridge/launcher tests (151 pass on POSIX; 138 pass + 13 POSIX-only skips on Windows under Bun; CI runs `node --test`), golden **43/43**
  (all candidate-recorded; strict runtime protocol green), **37** ADRs; version **0.21.2**
  (current tag; these totals are on main after v0.21.2; tags run only `release.yml`; all views
  on the Luna CSS Style API);
  `build/ui/app.js` **1,767,609 B** on main after v0.21.2 (tag: 1,746,880 B); `index.html` 1,831 B; one-time mount, all views and
  the session shell fine-grained through shared `components.mbt` (no root `render_to`),
  including Secrets/Retention, the session provider override and New-session/MCP discovery.
- **Update conventions.** When a change alters behaviour, a command, counts or layout, update
  the affected docs **in the same change**: current release notes (or a new
  `docs/releases/vX.Y.Z.md`), `docs/roadmap.md` when a phase ships, `docs/verification.md`,
  README, this map (and the WIT docs step); then run `just docs-check` and fix the docs, not
  the check. Claims must be measurable: benchmark numbers come from `bench/`, and what is
  unsolved is in [docs/limitations.md](docs/limitations.md), not implied to be fixed.
