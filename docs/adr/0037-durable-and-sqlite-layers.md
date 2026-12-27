# ADR 0037 — Storage layers: durable facts and the SQLite control plane

Status: accepted
Date: 2026-12-27
Related: [ADR 0020](0020-durable-session-journal.md) (host-owned journal, explicit resume),
[ADR 0025](0025-durable-facts-from-mainstream-engines.md) (facts, not judgments; idempotency),
[ADR 0032](0032-sqlite-wal-control-plane-store.md) (SQLite WAL control plane),
[ADR 0035](0035-person-console-registries-and-toolhost.md) (person registries, secrets out of the
DB, console-managed toolhost), [ADR 0036](0036-console-audit-detail.md) (schema v6 audit detail),
[ADR 0030](0030-containerized-console-and-socket-launcher.md) (containerized console),
[ADR 0031](0031-session-file-io-sources-workspace-artifacts.md) (session files and host-owned
facts), [ADR 0033](0033-model-proposed-tool-sedimentation.md) (tool control plane),
[ADR 0034](0034-local-host-bridge.md) (host bridge outside the durable stores).

## Update — 2026-12-27 (wave 2): Phase 2 read model and Phase 3 repository layer

Status stays **accepted**; the target layering in §1 is unchanged. Two more phases shipped on
main after Phase 1 (committed in `c08c2c3`; the current alignment edits are in the working tree). The original text below is preserved as
the accepted-at-date record; bracketed notes, this block and the alignment update below state what
changed. The target now
also names `console/repo` (the repository layer between composition/runtime and SQLite), and
`console/durable` exists as the read-only durable-facts model while its file-store half remains
pending.

**Phase 2 — `console/durable` read model + `GET /api/sessions/{id}/journal` (implemented).**
- New package `console/durable` (`sha256.mbt`, `journal.mbt`; 13 tests): a read-only model over
  host-owned `<home>/sessions/<id>/journal.jsonl`, `checkpoints/latest.json` and
  `memory/transcript.json`. Tolerant line parsing (malformed lines are warnings, earlier events
  stay readable), SHA-256 hash-chain verification (`verified`/`broken`/`absent`/`unreadable`),
  summary counts (events, kinds, `unknown` started operations, human messages, task counts,
  waits, waiting tasks), and checkpoint state (`missing`/`invalid`/`stale`/`verified`).
  A lagging checkpoint whose transcript digest matches stays **verified** with a non-zero
  `events_after_checkpoint`; a checkpoint whose `journalSeq` is ahead of the journal is
  **stale**. The newest **200** valid events are returned by default (0 returns none); the
  summary and checkpoint always cover the whole journal. No writes, repair, replay, advice or
  recommendation wording; reads never mutate the journal, checkpoint, transcript or directory.
- New API `GET /api/sessions/{id}/journal` (`console/server/durable_facts.mbt`, `routes.mbt`,
  `dispatch.mbt`; 2 tests). GET only — other verbs including `HEAD` answer `405` with
  `Allow: GET`; authentication (`401`) runs before `405`/`404`; a malformed/traversal id is
  `400` before any filesystem read; an unknown session is the same `404` as `/events`. A
  known session directory without `meta.json` is still readable; a launch-only record with no
  local session directory is `200` with `available:false`. The body has exactly six top-level
  keys — `session`, `available`, `events`, `summary`, `checkpoint`, `warnings`. It records no
  audit row, writes nothing, never returns the token, and is available to the token holder
  only; there is no model route or prompt. The response is the `console/durable` JSON
  projection over facts, not a decision.
- **Still pending in Phase 2:** the durable file/blob store is still in `console/launcher`
  (`files.mbt`, `human_files.mbt`, `artifact_manifest.mbt`, `git.mbt`, `tools.mbt`,
  `secrets.mbt`, `skills.mbt`, `toolhost.mbt`); there is no browser journal/checkpoint UI
  (the API is the only surface). The read model covers journal/checkpoint/transcript; the
  gateway usage ledger and toolhost idempotency state are not projected by it.

**Phase 3 — `console/repo` repository layer (implemented; direct-`@db` debt closed).**
- New package `console/repo` (`records.mbt` + `files`/`human_files`/`git`/`projects`/`audit`/
  `registry`/`skills`/`tools`/`discovery`/`loaders`/`repo`; no tests of its own): domain
  records and domain-oriented persistence functions for the control plane. `console/server`
  and `console/launcher` call `@repo`; `@db`/`limes/console/db` now appear only in
  `console/db` and `console/repo` (server/launcher manifests keep `console/db` only in
  their `for "wbtest"` blocks so tests can seed the DB). `repo.audit_sink()` is the
  repo-backed `@core.ConsoleAuditSink`; DB row mapping is private to repo/db. The repository
  has no task/model policy and no filesystem/spawn/network/secret work; HTTP/domain validation
  stays in core/server/launcher, persistence consistency guards (for example the guarded MCP
  discovery save) live in repo, and the DB half of a cross-store use case is still coordinated
  by composition (durable-first/outbox is Phase 4).
- `console/server` production direct `@db` references: **0** (was **131**); `console/launcher`:
  **0** (was **28**). `scripts/check-console-layers.sh` now allows `@db`/`limes/console/db`
  only in `console/db` and `console/repo`, keeps `console/core` and `console/durable` off
  both, and fails if the server/launcher counts rise above **0/0**; it printed 6 `ok` lines
  and walked 88 production files / 8 manifests at wave 2 (wave 3 adds the core `@fs`-free
  rule: see below). Behavior is unchanged (25 audit actions and
  schema-v6 detail, audit read API, Projects CRUD, file facts, skills rollback, tool
  proposals/grants, MCP discovery, provider/MCP/active-tool loading, toolhost status); tests
  changed only where types moved.
- **Still pending after wave 2 (wave 3 below closes the core filesystem part):** extracting
  the repository/durable/runtime ports into core and moving `console/core`'s remaining
  filesystem access (quota, retention and secret-store reads; MCP catalog writes) behind
  ports; aligning the adapter seam with
  [ADR 0032](0032-sqlite-wal-control-plane-store.md) Phase 3 (Postgres).

**Still not implemented (stated honestly, after wave 3; wave 4 below ships the MCP-catalog
outbox/reconciler first slice and leaves the rest of Phase 4 pending):** main file/blob-store
extraction out of `console/launcher` (Phase 2); a journal/checkpoint UI (API only); the target
repository/runtime ports for the remaining file/store operations and the Postgres seam
(Phase 3); the remainder of Phase 4 (outbox rows for other cross-store writes, outbox pruning,
UI, automatic retry); `session.db`/`usage.db` (ADR 0032 Phase 2) and Postgres (ADR 0032
Phase 3); K8s toolhost lifecycle/skill delivery (parked, below).

**Freehand for the new code.** The journal endpoint is read-only facts for the token holder: it
adds no model route, prompt, policy, advice, ranking, retry/replay/resume, auto-adopt or
audit/write; a `stale` checkpoint and an `unknown` start are reported as facts and never acted
on. The repository layer adds no policy surface: it maps rows, returns records and performs
persistence use cases; it cannot spawn, write files, reach the network or read secrets/keys.

## Update — 2026-12-27 (alignment): target arrows, current state and Freehand wording

No new implementation or decision; this aligns the ADR text with the implemented tree and the
Freehand boundary:

- **Target diagram arrows** now point from dependent to dependency (core → interfaces;
  adapters → core ports/records; composition → all adapters; runtime → repository; repository →
  SQLite), matching the layer rule that core depends on interfaces/ports only. The
  **implemented** graph (`console/server` calls `console/repo` and `console/durable`; `console/launcher`
  calls `console/repo`; wave 3 adds the MCP catalog sink and secret-read port) is in
  [architecture](../architecture.md#storage-layers-durable-facts-and-the-sqlite-control-plane).
- **Scope corrections:** Phase 2's read model is journal/checkpoint/transcript only (a
  toolhost-state projection is not part of it); core's remaining filesystem access (closed in
  wave 3 below) includes secret-store reads and MCP catalog writes; repository/runtime/durable
  core-held ports are Phase 3 remainder; the repository has no task/model policy (only
  persistence mapping and consistency guards).
- **Freehand:** the HTTP journal route is token-holder only (not a model route or prompt); there
  is **no outbox/reconciler today** (superseded by wave 4: the MCP-catalog first slice
  below), so no automatic retry exists; if Phase 4 adds them they
  retry only idempotent host-owned storage writes, never task/tool/LLM calls and never
  auto-resume/replay. `unknown` stays unknown and a `stale` checkpoint is a fact.

## Update — 2026-12-27 (wave 3): core filesystem-free, durable adapters and ports

Status stays **accepted**; no schema, WIT, route or Freehand-policy change. This wave closes
the remaining `console/core` filesystem access behind ports and durable adapters:

- **`console/core` production code is filesystem-free** (`@fs` remains only in core test
  files). Moved:
  - retention sweep → `console/durable/retention.mbt` (only removes old `<home>/ephemeral/`
    copies; `sessions/` never in scope); `console/server` retention handlers and
    `console/src`'s periodic task call it;
  - usage-ledger read → `console/durable/usage_ledger.mbt` (missing => empty; Rust-style
    errors; strict UTF-8); core keeps only the pure `sum_spend`/`sum_spend_text`, and the
    server composes the reader with the pure sum for the spend quota;
  - MCP catalog writes/mkdir/list → `console/durable/mcp_catalog.mbt` behind a new core
    **`McpCatalogSink`** port; core keeps catalog content, enable rule, session-id
    validation and the rewrite set; the server installs the sink at composition;
  - secret-store read/health → `console/durable/secrets.mbt` behind a new core
    **`SecretReadPort`**; core keeps pure id validation/validation short-circuits; the launcher
    remains the only secret writer/deleter.
- **Ports installed at composition (`console/server/server.mbt::build_state`)**: audit sink
  (`ConsoleAuditSink` → `repo.audit_sink()`), `McpCatalogSink` → durable catalog sink,
  `SecretReadPort` → durable secret reader. Durable modules import no core; the server maps
  them onto the core port structs.
- **Gates tightened:** `scripts/check-console-layers.sh` adds "production core uses no `@fs`"
  (7 `ok` lines, 92 production files / 8 manifests, server/launcher `@db` 0/0); the security
  gate's write allow-list now permits only `console/durable/retention.mbt` and
  `console/durable/mcp_catalog.mbt` beyond launcher/session/src writers, removes core writes,
  and checks the retention-only-ephemeral rule on the durable module.
- **Tests:** MoonBit total **813** (wasm 116, js 111, native 586); console **524** = src 98,
  server 88, core 66, launcher 156, session 41, db 48, repo 0, durable 27. Durable tests move
  retention (6) and usage-ledger read (3), add catalog (3) and secret read/health (2) plus
  core port tests.
- **Still pending, stated honestly:** the main file/blob store (uploads, sources, workspaces,
  snapshots, Git seeds, tools, skills, human files, secret writes) remains in
  `console/launcher` (Phase 2); target core-held repository/runtime ports for the remaining
  file/store operations and the Postgres seam (Phase 3); schema-v7 outbox/reconciler
  (Phase 4; wave 4 below ships the MCP-catalog first slice); journal UI; `session.db`/`usage.db`.
- **Freehand:** durable writes only derived MCP catalogs and removes old ephemeral copies;
  it never writes/repairs journal or checkpoint facts, never auto-adopts/resumes/retries.
  Secret values are read only by the durable adapter for core/server leases and the
  person-triggered discovery probe (never logged/DB/argv/catalog). Core keeps policy and
  validation; no port adds a model route, prompt or automatic decision.

## Update — 2026-12-27 (wave 4): Phase 4 first vertical slice — schema v7 outbox and reconciler for MCP catalog projections

Status stays **accepted**; no WIT, route-policy, audit-action or secret-boundary change. This is
the **first vertical slice of Phase 4**, not the whole phase: it adds the transactional outbox
(schema v7) and an explicit, person-triggered reconciler for **derived MCP catalog projections
only**. The rest of Phase 4 — outbox rows for the other cross-store writes, outbox pruning, a UI,
and any background/automatic reconciler retry — remains debt, listed at the end of this block and
in the consequences.

- **Schema v7 (`console/db/outbox.mbt`, `schema.mbt`):** a new `outbox` table
  `(id INTEGER PRIMARY KEY AUTOINCREMENT, created_at, fact_kind, fact_id, action, target,
  attempts, status CHECK IN ('pending','done','failed'), last_error, detail_json)` plus index
  `outbox_status_id(status, id)`. Migration **v6→v7** only creates the table/index and preserves
  every existing row and trigger; a fresh DB ends at v7; v1–v6 migrate; an older console refuses
  a v7 DB (no downgrade). `status` is `pending` (enqueued, not yet attempted), `done` or
  `failed` (last attempt failed); `open` means pending + failed. Every done/failed mark
  increments `attempts`; `done` clears `last_error`; `failed` stores bounded factual error text
  (≤1000 chars, no secret/credential/value/argv; it may name the failed host path and is only
  exposed to the person-token API/console log). `detail_json` is a fixed
  `{"reason":"<mutation>"}` object; the fact id is its own column. Rows are **never deleted** in
  this slice: there is no outbox retention/pruning yet.
- **Same-transaction enqueue:** one `refresh_mcp_catalogs` row (`target="mcp/catalogs"`) is
  inserted inside the **same SQLite transaction** as the fact for `upsert_mcp_server`
  (fact_kind `mcp_server`, fact_id server name, reason `upsert_mcp_server`),
  `delete_mcp_server` (only when a row was actually deleted, reason `delete_mcp_server`),
  `set_mcp_server_allowlist` (`mcp_server`, reason `set_mcp_server_allowlist`), `activate_tool`
  (fact_kind `tool`, fact_id tool id, reason `activate_tool`), `revoke_tool` (`tool`, reason
  `revoke_tool`) and `save_toolhost` (fact_kind `toolhost`, fact_id `"singleton"`, reason
  `save_toolhost`). A failed/missing delete, a validation failure or any rolled-back mutation
  enqueues nothing; a failed outbox insert rolls the fact back (tested in both directions). An
  idempotent allowlist re-set still enqueues. Enqueue is private to `console/db`; the repository
  layer (`console/repo/outbox.mbt`) exposes only read/mark use cases and counts — there is no
  public enqueue API. `console/repo` now has its own tests (`outbox_wbtest.mbt`, 2).
- **Explicit-boundary materialization:** `console/server/mcp_registry.mbt` still derives the
  global and per-session catalogs at existing explicit boundaries (startup, MCP server/tool/
  toolhost mutations). `refresh_mcp_registry` now loads the effective control, computes the
  signature, and materializes when **the signature changed OR an open `refresh_mcp_catalogs` row
  exists** (`count_open_outbox_action`), so an enqueued row always forces an actual idempotent
  write (including repairing a deleted/stale catalog whose signature is unchanged). Only after a
  successful materialization does `state.mcp_signature` advance and do open action rows become
  `done`; on materialization failure it warns, leaves the signature unadvanced and marks open
  action rows `failed` with the factual error. The global and per-session writes are both
  attempted and their errors joined, so a partial failure can leave one new catalog file; the
  catalogs are non-authoritative, the signature stays old and the rows stay failed, and the next
  explicit boundary or person reconcile repairs them (no atomic rollback across catalog files is
  claimed). A failed open-row count conservatively materializes instead of marking rows done
  without a write; DB mark failures are warnings only. With an unchanged signature and zero open
  rows there is no file I/O and no marking. `state.mcp` still reflects the newly loaded effective
  control for leases/policy.
- **Reconciler and facts API (`console/server/outbox.mbt`, `routes.mbt`, `dispatch.mbt`):**
  `GET,HEAD /api/outbox` returns facts newest-first (`id DESC`) with `status` default `open`
  (allowed `open|pending|failed|done|all`), `limit` default 50 clamped to 200, invalid values
  `400`, and body `{summary:{pending,failed,done}, status, limit, rows:[{id,created_at,fact_kind,
  fact_id,action,target,attempts,status,last_error,detail}]}` where `detail` is parsed JSON
  (empty/malformed => `{}`) and `summary` covers every status. `POST /api/outbox/reconcile`
  (strictly person-triggered; `limit` default 20 clamped to 100; invalid `400`) lists open rows
  `id ASC`, groups by action, materializes the catalogs once per batch for
  `refresh_mcp_catalogs`, marks those ids done/failed, marks unknown actions failed with the
  factual `no reconciler handler for outbox action "<action>"`, and returns `200` facts
  `{processed, done, failed, summary, results:[{id,action,fact_kind,fact_id,status,last_error}]}`
  even when rows failed; only **outbox-table** read/mark (and summary/list) errors are `500` — an
  effective-control/registry read failure, catalog write failure or unknown action is a failed
  fact with `200`. It is idempotent for the produced action (a clean second pass returns
  `processed:0`) and adds no audit row (the 25 actions are unchanged), no model
  route/prompt and no secret values. Both routes use the existing person bearer auth, exact-path
  routing, `Allow` and auth-before-404/405. A fresh console home records one `toolhost` outbox row
  during startup toolhost refresh, which startup refresh materializes and marks done — the
  baseline is one `done` row.
- **No background retry; startup explicit boundary + report:** `initialize_registries` still
  runs the existing startup `refresh_mcp_registry`; because a new process starts with no
  signature, startup materializes the catalogs and, on success, resolves open
  `refresh_mcp_catalogs` rows (a failed write marks them failed). It then prints a warning when
  pending+failed > 0 (`N derived-projection outbox row(s) need reconciliation (pending P, failed
  F); POST /api/outbox/reconcile retries host-owned catalog writes`). It never calls
  `POST /api/outbox/reconcile`; there is no background loop, no automatic reconciler and no UI
  panel (API + startup warning only). The startup refresh is an existing explicit boundary for
  idempotent derived catalogs, not a task/tool/LLM retry or automatic adoption of facts.
- **Freehand:** the outbox/reconciler is host-owned storage maintenance, not task policy. Rows
  and API output are facts — `pending`/`failed`/`done`, `attempts`, bounded `last_error` — with no
  advice, ranking, auto-resolution or retry classification. The reconciler writes only the
  derived MCP catalogs (never authority; the gateway lease/policy stays authoritative) and never
  changes DB facts (MCP servers, allowlists, tools, grants, toolhost rows, secrets), never
  launches/starts a toolhost or session, never reads the host journal/checkpoint, never retries a
  task/tool/LLM call, never auto-adopts/repairs facts or auto-resumes/replays. The person triggers
  the reconciler; startup may run the existing explicit-boundary catalog refresh and resolve open
  refresh rows (idempotent host-owned writes). No outbox row or `last_error` is exposed through a
  model route, prompt, tool, capability or catalog: the outbox API is person-token only and the
  outbox adds no new mount. Locally the agent gets `<home>` read-only at `/state`; `console.db` is
  `0600` on that bind, so readability follows the existing uid/permissions boundary (ADR 0032),
  not an outbox-specific gate. `last_error` holds no secret/credential/value/argv; it may name the
  failed catalog path, visible only to the person-token API/console log. The startup warning is a
  fact, not a recommendation.
- **Tests and counts:** MoonBit **831** (wasm 116, js 111, native **604**); console **542** = src
  98, server **95**, core 66, launcher 156, session 41, db **57**, repo **2**, durable 27; gateway
  54; forge 8. Shell checks **1931** (unchanged; no new shell suite/gate line); layer gate still 7
  `ok` lines with **95 production files / 8 manifests** (three new production files:
  `console/db/outbox.mbt`, `console/repo/outbox.mbt`, `console/server/outbox.mbt`); server/launcher
  `@db` 0/0; 37 ADRs; 25 audit actions; 20 interfaces; 43 golden cases. Wave-4 tests: db +9
  (`outbox_wbtest.mbt`: fresh v7, v6→v7 migration, six enqueue sites, rollback both directions,
  filters/counts/mark/limits), repo +2, server +7 (`outbox_wbtest.mbt`: routes/auth/Allow/GET/POST
  validation, explicit boundary marking + deleted-catalog repair, forced write failure then
  reconcile repair, bounded/idempotent batch, unchanged facts, and a restart test showing the
  startup explicit boundary resolves a failed refresh row once the blocker is gone).
- **Still pending, stated honestly:** Phase 4 remainder — outbox rows for the other cross-store
  writes (file seeds/uploads/workspaces/snapshot blobs, human files, Git seeds, skills staging/
  index, tool artifacts/candidates/active dirs), outbox retention/pruning, a person UI for
  outbox/reconciler, and any background/automatic reconciler retry (none today; startup/explicit
  boundaries may materialize idempotent catalogs); the main file/blob store still lives
  in `console/launcher` (Phase 2 remainder); target repository/runtime ports for the remaining
  file/store operations and the Postgres seam (Phase 3); a journal/checkpoint UI (API only);
  `session.db`/`usage.db` (ADR 0032 Phase 2) and Postgres (ADR 0032 Phase 3); K8s toolhost
  lifecycle/skill delivery (parked). Only MCP catalog projections are outbox-backed; nothing
  else claims durable-first/outbox coverage yet.

## Context

### Durable facts and the SQLite control plane exist — and their boundaries leak

Two storage stories have grown beside each other:

- **Host-owned durable facts** ([ADR 0020](0020-durable-session-journal.md),
  [ADR 0025](0025-durable-facts-from-mainstream-engines.md)): an append-only, hash-chained
  `<session>/journal.jsonl`, a verified `checkpoints/latest.json` snapshot, a factual recovery
  briefing built on explicit `limes run --session <id> --resume`, and a toolhost idempotency
  record of started/finished/unknown tool calls (`LIMES_TOOLHOST_STATE`). The host, the gateway
  and the toolhost each write their own facts; the transcript stays the model's memory.
- **The console's SQLite WAL control plane** ([ADR 0032](0032-sqlite-wal-control-plane-store.md),
  schema v6 via [ADR 0036](0036-console-audit-detail.md); schema v7 adds the outbox in wave 4
  below): `<home>/console.db` holds launches,
  `request_id` idempotency, quota/retention inputs, the 25-action `console_audit`, file-facts and
  human-file metadata, Projects, tool/build/grant/control-event rows and the person registries
  (providers, MCP servers, skills, secret metadata, toolhost singleton); secret values and all
  byte stores stay files.

Both are real and tested, but the seams between them and their callers are leaky:

1. **Core imports the SQLite adapter.** `console/core` production code imported `console/db`:
   `ProviderControl::from_rows`/`from_db` and `McpControl::from_rows`/`from_db` took
   `@db.*Row` values, and `console/core/audit.mbt` called `@db.append_audit` and
   `@db.control_db_path` directly. Domain validation and audit-recording therefore depended on
   the SQL adapter and its row shapes.
2. **Server and launcher call `@db` directly.** Without a port in between, `console/server` and
   `console/launcher` call `console/db` functions at many sites (before moving core's DB reads
   out, **121** server and **28** launcher production `@db` references; after the inversion the
   server composition layer owns the provider/MCP/active-tool loads in `mcp_registry.mbt` (+8)
   and the SQLite audit sink (+2), so the recorded baseline is **131** server / **28** launcher;
   driven to **0/0** in the Phase 3 update above). SQL row knowledge is spread through transport and runtime code, so swapping the store
   (Phase 3 Postgres, a different adapter) or testing the layers separately is not possible
   without editing all of them.
3. **The file store lives inside the runtime adapter.** `console/launcher` owns both the
   runtime (container/Pod lifecycle, Engine API, K8s, mounts) and the durable-file stores
   (uploads, seeds, snapshot blobs, human files, `project.md`, repo seeds, tool artifacts,
   skill bytes, secret files). A change to durable storage therefore touches the process
   launcher, and "runtime-only" is not a testable boundary.
4. **Continuation did not use the durable facts.** Console continuation re-launched a session
   without passing `--resume`, so the host's journal and checkpoint were never consulted for a
   console session: the model started fresh even though the host had a recovery briefing.
   The console also has no read model for the host journal/checkpoint — the durable facts are
   invisible to every console surface (now implemented as the read-only
   `GET /api/sessions/{id}/journal` in the Phase 2 update above).
5. **Managed toolhost idempotency state was ephemeral.** The console-managed local
   `limes-toolhost` container mounted only tmpfs `/tmp` and set neither `LIMES_TOOLHOST_STATE`
   nor a persistent state directory, so its idempotency records (started/finished/unknown)
   disappeared every time the container was recreated. A recreated container could not know
   that a key had already been started.
6. **Cross-store writes have no durable-first protocol or outbox.** A logical change can touch
   `console.db` rows and durable files (seed materialization, snapshot blobs, derived MCP
   catalogs, skill staging) in separate steps. Known failures roll back (documented in
   [ADR 0031](0031-session-file-io-sources-workspace-artifacts.md)), but a crash between the
   steps can leave a derived file missing or stale with no durable pending marker and nothing
   that reports or retries the host-owned projection. Derived files (MCP catalogs, skill index,
   `workspace.diff`, snapshots) are written at explicit boundaries, yet pending/failed state is
   not recorded anywhere.
7. **Derived and durable data are not separated as a rule.** Some files are authoritative
   durable facts (journal, checkpoint, usage ledger, toolhost state, seeds, human files) and
   some are derived projections (MCP catalogs, skill index, workspace diff, staged copies).
   The code base has no written ownership matrix or dependency rule; [ADR 0032](0032-sqlite-wal-control-plane-store.md)
   settled the DB-vs-files split, not the layer/port/ownership split inside the console.

### What this decision must respect

- **Facts, not judgments; explicit resume** ([ADR 0020](0020-durable-session-journal.md),
  [ADR 0025](0025-durable-facts-from-mainstream-engines.md)): a started record without a
  finished record is **unknown**, not failed; the host never retries, replays, resumes or
  replans on its own; the transcript stays the model's memory.
- **One writer per fact** ([ADR 0032](0032-sqlite-wal-control-plane-store.md),
  [ADR 0035](0035-person-console-registries-and-toolhost.md)): the console is the only
  `console.db` writer, WAL stays single-replica/local-FS, the toolhost never touches the DB,
  and secrets never enter the DB or durable JSON.
- **Freehand**: the model decides the task and next action; the environment supplies facts and
  bounds; host records are observed facts, not policy; derived files are materialized at
  explicit boundaries and never silently stale; no auto-capture, auto-grant, auto-enable/disable
  or auto-recovery.
- **MoonBit first** ([ADR 0022](0022-moonbit-first-language-policy.md)): the new durable
  adapter is a MoonBit package (`console/durable`), not a new Rust process.
- **Existing trust boundaries** ([ADR 0030](0030-containerized-console-and-socket-launcher.md),
  [ADR 0031](0031-session-file-io-sources-workspace-artifacts.md),
  [ADR 0034](0034-local-host-bridge.md)): no agent-visible key, no host mount, no write path
  from the model to any registry, DB row or durable fact; the host bridge stays outside the
  durable stores.

## Decision

### 1. Target layers and dependency direction

The target is a layered console store with ports, and durable writers that remain outside the
console:

```mermaid
flowchart LR
  subgraph WRITERS["Durable writers — each owns its facts"]
    HOST["limes host<br/>journal.jsonl · checkpoints/ · session record"]
    GW["gateway<br/>audit/usage.jsonl"]
    TH["limes-toolhost<br/>tools/state/idempotency.json"]
    CONSOLE["console process<br/>(sole console.db + file-store writer)"]
  end

  subgraph LAYERS["Console layers (ADR 0037)"]
    IF["interfaces<br/>WIT · JSON schemas · HTTP wire<br/>core domain records + port shapes"]
    CORE["core / ports<br/>policy · validation · audit/catalog/secret-read ports<br/>no @db · no @fs · no adapter imports"]
    DUR["durable adapter<br/>console/durable (Phase 2)<br/>read model + catalog/retention/usage/secret adapters<br/>catalog store outbox-backed (wave 4); main file-store home pending"]
    REPO["repository layer<br/>console/repo (Phase 3)<br/>domain records · persistence use cases · outbox read/mark"]
    SQL["SQLite adapter<br/>console/db<br/>only SQLite caller · schema v1–v7/migrations · outbox table"]
    RUNTIME["runtime adapter<br/>console/launcher<br/>runtime-only target; file store today"]
    READ["read model<br/>console/session<br/>session directory"]
    COMP["composition + transport + reconciler<br/>console/server · console/src"]
  end

  CORE --> IF
  DUR --> CORE
  SQL --> CORE
  RUNTIME --> CORE
  REPO --> CORE
  COMP --> CORE
  COMP --> DUR
  COMP --> REPO
  COMP --> RUNTIME
  COMP --> READ
  RUNTIME --> REPO
  REPO --> SQL
  DUR -. "read-only facts" .-> HOST
  SQL --- CONSOLE
  RUNTIME -->|"Engine API / K8s"| HOST
```

Arrows point from dependent to dependency: core depends on the interface/port shapes; adapters
depend on core ports/records; composition wires all adapters. (The **implemented** graph —
where `console/server` calls `console/repo`/`console/durable` and `console/launcher` calls
`console/repo` — is in
[architecture](../architecture.md#storage-layers-durable-facts-and-the-sqlite-control-plane).)

| layer | packages (target) | may depend on | owns |
|---|---|---|---|
| **interfaces** | `kernel/wit-agent`, `schemas/`, HTTP/JSON wire records, core domain records and port shapes | nothing application-specific | cross-boundary contracts; domain record shapes (`ProviderRecord`, `McpServerRecord`, audit record) that core and adapters share without importing each other's internals |
| **core / ports** | `console/core` | interfaces only | domain policy, validation, audit decisions, derived-catalog/rules, pure sums; calls ports/callbacks installed at composition (audit sink, MCP catalog sink, secret-read port); **no** `@db`, no `console/db`, no `console/launcher`, no `@fs`, no SQLite, no process spawn |
| **durable adapter** (Phase 2; read model + first file adapters implemented) | `console/durable` | interfaces, core ports | read-only durable-fact read model over host-owned journal/checkpoint/transcript; durable retention sweep (`ephemeral/` only), derived MCP catalog store (outbox-backed from wave 4), usage-ledger read and secret read/health; target home for the main file stores moved out of the runtime adapter (**main file-store half still pending**); **no** SQLite, no spawn |
| **repository layer** (Phase 3) | `console/repo` (created) | `console/db`, `console/core` records | domain records and persistence use cases over `console/db`; DB row mapping, transactions that belong to one control-plane use case, outbox read/mark use cases, and the repo-backed audit sink; no task/model policy (only persistence guards), no filesystem/spawn/network/secret work |
| **SQLite adapter** | `console/db` | interfaces, core records | `console.db` schema v1–v7, migrations, transactions, queries and append-only/trigger rules; the **only** package that calls `moonbit-community/sqlite3`; writes the schema-v7 outbox row inside the same transaction as the fact (`refresh_mcp_catalogs` for the six MCP/tool/toolhost mutations); no policy, no process spawn |
| **runtime adapter** | `console/launcher` | interfaces, core ports, the runtime Engine API/K8s, `console/repo` | container/Pod/process lifecycle, mounts, bootstrap, soft stop; **target runtime-only**; today it still owns the main file store and secret writes (Phase 2 debt) and calls `console/repo` (no direct `@db` since Phase 3) |
| **read model** | `console/session` | session directory layout only | display read model for `sessions/<id>/`; the host is the writer |
| **composition + transport** | `console/server`, `console/src`, tests | all adapters + core | MoonBack HTTP routing, auth, adapter wiring, audit/catalog/secret-read port installation, outbox facts API + explicit-boundary catalog materialization + person-triggered reconciler + startup report, host entry/bootstrap, retention task, test helpers |
| **durable writers** (outside the console) | `crates/host`, `gateway/`, `crates/toolhost` | their own crates | their facts only: journal/checkpoint/session record; usage ledger; toolhost idempotency state. No console package writes these, and no writer imports another's store |

**Dependency rule.** The **target** is interfaces ← core ← {durable adapter, SQLite adapter,
runtime adapter, repository layer}; composition depends on all of them; adapters do not depend
on each other except through core records/ports and the composition-owned seams (`console/repo` →
`console/db`; `console/launcher` → `console/repo`). **Implemented today:** the audit sink, MCP catalog sink and
secret-read port are core-held ports (composed by `console/server` over `console/repo` /
`console/durable`); server/launcher still call `console/repo`/`console/durable` directly, and
`console/launcher` still owns the main file store. Wave 4 adds the schema-v7 outbox and an
explicit person-triggered reconciler for the MCP catalog projection: the DB enqueues in the
mutation's transaction, `console/repo` exposes read/mark use cases, and `console/server` owns
the facts API, startup report and explicit-boundary materialization. **Gated today:** `scripts/check-console-layers.sh` enforces only `console/db` imports SQLite,
`@db`/`limes/console/db` are confined to `console/db` and `console/repo`, `console/server` and
`console/launcher` production files reference no `@db` (0/0; their manifests keep `console/db`
only in `for "wbtest"` blocks), `console/core` production files import no `console/db`, mention
no `@db` and perform no filesystem I/O (`@fs` is test-only in core). `scripts/check-console-security.sh`
separately gates process spawn (only `console/launcher`/`console/src`), key naming and the
file-write allow-list (now launcher/session/src plus durable's retention and MCP catalog
stores). Exclusivity of host journal/checkpoint reading by `console/durable` is a code/test
convention (no dedicated source gate yet). Extracting the repository/runtime ports for the
remaining file/store operations into core, plus the Postgres seam, is the remaining Phase 3
work.

### 2. Package mapping and the debt this change does not pay

| package | role now | target role | status / debt |
|---|---|---|---|
| `console/core` | policy, validation, audit decisions, catalog content, pure spend sum, session-id/secret-id validation; **filesystem-free** | ports + domain records; adapter-free | Phase 1: off `@db` (domain records + audit sink port). Phase 3 (wave 3): off `@fs`; owns `McpCatalogSink` and `SecretReadPort`; retention/usage-ledger file work moved to `console/durable` |
| `console/db` | SQLite adapter (only caller), schema v1–v7, migrations, legacy importer, outbox table + same-transaction enqueue | same; schema-v7 outbox for more projections in Phase 4 | schema-v7 outbox first slice implemented (`outbox.mbt`); remains the only `console.db` writer and only SQLite importer |
| `console/repo` | repository layer over `console/db` (created in Phase 3) | repository layer over `console/db`: domain records + persistence use cases | implemented: server/launcher call it; `repo.audit_sink()` backs the core audit port; row mapping private to repo/db; wave 4 adds `outbox.mbt` read/mark/count use cases (2 tests; repo now has its own tests) |
| `console/launcher` | container/Pod lifecycle **and** the main file store (`files`, `human_files`, `artifact_manifest`, `git`, `tools`, `secrets` write/delete, `skills`, `toolhost`) | runtime adapter only | main file store still lives here (**Phase 2 debt**); retention sweep, MCP catalogs, usage-ledger and secret **reads** are now in `console/durable`; direct `@db` is **0** since Phase 3 (calls `console/repo`) |
| `console/durable` | read model + retention/catalog/usage-ledger/secret-read adapters | durable-fact read model + durable file-store home | **Phase 2 read model:** journal/checkpoint/transcript + `GET /api/sessions/{id}/journal`; **Phase 3 wave 3:** `retention.mbt` (ephemeral sweep), `mcp_catalog.mbt` (derived catalogs behind core port), `usage_ledger.mbt` (read), `secrets.mbt` (read/health behind core port); wave 4 makes the derived catalog store outbox-backed; main file store and file-store home still pending |
| `console/server` | MoonBack HTTP, auth, composition, DB writes through `console/repo`, port installation (`build_state`), outbox facts API + reconciler | composition/transport; HTTP → core ports/adapters | direct `@db` is **0** since Phase 3 (calls `console/repo`); keeps its DB writes (project, tool/control-event, registry rows) through `console/repo`; installs audit, MCP-catalog and secret-read ports; wave 4 adds `GET,HEAD /api/outbox`, `POST /api/outbox/reconcile`, explicit-boundary materialization/marking and the startup report (no auto retry) |
| `console/src` | host entry (`setup`/`start`/`down`/`bridge`/`serve`), retention background task | host entry/composition | host bootstrap; calls `console/durable` for the periodic retention sweep; no durable-fact ownership |
| `console/session` | session-directory read model | unchanged | not a writer; the host owns the record |
| `crates/host`, `gateway/`, `crates/toolhost` | durable writers | unchanged | own journal/checkpoint/session record, usage ledger and toolhost idempotency state |

The layer gate `scripts/check-console-layers.sh` (in `just check`) makes the boundary
measurable: only `console/db` may import `moonbit-community/sqlite3`; `@db`/`limes/console/db`
are confined to `console/db` and `console/repo` (with `console/server`/`console/launcher`
keeping `console/db` only in their `for "wbtest"` blocks); `console/core` production files must
not import `console/db`, mention `@db` or call `@fs`; and the direct `@db` counts in
`console/server` and `console/launcher` must stay **0**. The ceilings are fixed at 0/0; any
regression fails; wave 4 walks **95 production files / 8 manifests**, still 7 `ok` lines. The
security gate additionally allows file writes beyond launcher/session/src only in
`console/durable/retention.mbt` (ephemeral only) and `console/durable/mcp_catalog.mbt` (derived
catalogs); the outbox tables live in `console.db`, so no file-write allow-list entry is added.

### 3. Ownership matrix: one owner per fact

| fact | sole writer | store | readers / projections |
|---|---|---|---|
| model memory / transcript | the model (`memory.write`, or editing the file) | `<session>/memory/transcript.json` (old `<session>/transcript.json` symlink) | host (reads fresh each turn; writes back exactly what it was given), model; **not evidence** |
| session record (`meta.json`, `exec.jsonl`, `log/`, `host.pid`) | host (`limes`) | `sessions/<id>/` | console/session, `crates/session`, `limes watch`, console quotas |
| durable journal + checkpoint | host (`limes`) | `<session>/journal.jsonl`, `<session>/checkpoints/latest.json` | host briefing/summary, `limes journal`; console via `console/durable` read model (`GET /api/sessions/{id}/journal`) — read-only |
| launch record, `request_id` idempotency, quota/retention inputs, `console_audit`, file-facts/human-file metadata, Projects, tool/build/grant/control-event rows, person registry rows | console, through `console/db` (repository use cases in `console/repo`) | `<home>/console.db` (+ `-wal`/`-shm`) | console API/UI, launcher/core via `console/repo`/ports; never the toolhost, never a session container |
| outbox rows (derived-projection work: `fact_kind`/`fact_id`, `action`, `target`, `attempts`, `status`, bounded `last_error`, fixed `detail_json`; never a secret/credential/value/argv) | `console/db` inside the fact's own SQLite transaction (`refresh_mcp_catalogs` rows for six MCP/tool/toolhost mutations); transitions (done/failed/attempts) only through `console/repo` outbox use cases | `<home>/console.db` `outbox` table (schema v7, `(status,id)` index; rows are not pruned yet) | `console/repo` read/mark use cases; `console/server` explicit-boundary materialization, `GET,HEAD /api/outbox`, `POST /api/outbox/reconcile`, startup warning; never the model, toolhost or session container |
| gateway usage ledger | gateway | `<home>/audit/usage.jsonl` (hash-chained) | `limes-audit`, console quotas via `console/durable/usage_ledger.mbt`; read-only to others |
| toolhost idempotency state | toolhost | managed container: `<home>/tools/state/idempotency.json` mounted at `/state/idempotency.json` | toolhost only; the console never interprets it, and it is not in `console.db` |
| file bytes: snapshots, uploads, seeds, repo seeds (`.git`), `workspace.diff`, tool artifacts (`tools/candidates/`, `tools/active/`), skill bytes (`skills/`), human files and `project.md` | console stores (`console/launcher` main store today; `console/durable` target) or the host for workspace/diff | `<home>/files/`, `uploads/`, `workspaces/`, `tools/`, `skills/`, `human/` | console API/UI, host/agent per mount, toolhost (`tools/active` read-only) |
| ephemeral work copies (`ephemeral/<session>/…`) | removed by `console/durable/retention.mbt` (age sweep only; never `sessions/`) | `<home>/ephemeral/` | console retention API/UI; backup skips |
| secret values (provider/MCP credentials, `git.token`) | console secret store (`<secrets_dir>/<sec_…>`, `0600`; local `/config/secrets`); written/deleted by `console/launcher/secrets.mbt`; read/health by `console/durable/secrets.mbt` through core's `SecretReadPort` | files outside `<home>`; **never** in `console.db` or any durable JSON | console `core`/`server`/`launcher` only; never the DB, audit, logs, agent, catalog, argv or toolhost |
| derived MCP catalogs | `console/durable/mcp_catalog.mbt` through core's `McpCatalogSink` (content built by core from DB rows), at explicit boundaries (startup, MCP/tool/toolhost mutations) and via the person-triggered reconciler; triggered when the effective control signature changes or an open `refresh_mcp_catalogs` outbox row exists (`mcp/catalog.json`, `mcp/catalogs/<session>.json`) | files | agent (read-only), console; the gateway lease/policy is authoritative; derived, never authority; outbox rows/API are facts, not advice |
| host-bridge grants | host bridge (memory; `host-bridge.json` is host-side state) | bridge memory + `<home>/host-bridge.json` (`0600`) | host entry only; **not** a durable fact, not in `console.db`/audit/backups |

Rules: exactly one writer per fact; other components read through a port, read model or
derived projection; a derived file never becomes a second source of truth; two stores never
write the same fact; `console.db` carries no secret value or Git token; the DB is not a task
queue, planner or scheduler.

### 4. Cross-store writes: durable-first, outbox and reconcile (Phase 4)

**Durable-first (target rule; first slice implemented for MCP catalogs).** The target rule is
that when one logical change spans stores, the owning durable fact is written first, then
derived files/projections are materialized at an explicit boundary: a crash after the fact
leaves the fact intact and the projection visibly pending; a crash before the fact leaves
nothing claimed. **Wave 4 implements this for the derived MCP catalogs only:** the control-plane
fact (MCP server/tool/toolhost mutation) and its `refresh_mcp_catalogs` outbox row commit in one
SQLite transaction; existing explicit boundaries and the person-triggered reconciler materialize
the catalogs and mark the row `done` or `failed`; the startup explicit boundary also materializes
and can resolve open refresh rows, then reports any rows still unresolved (no background retry
loop). For the other cross-store writes (file seeds/uploads/workspaces, snapshot blobs, human
files, Git seeds, skills staging/index, tool artifacts/candidates/active dirs), materialize-
before-launch and rollback on known errors ([ADR 0031](0031-session-file-io-sources-workspace-artifacts.md))
stay as they are and there is no outbox row yet; a crash between DB and file steps can still
leave those projections missing/stale until the next explicit boundary. That is debt, not
claimed closed.

**Outbox (schema v7; first vertical slice implemented).** The `outbox` table is defined in the
wave-4 update above: `id`/`created_at`/`fact_kind`/`fact_id`/`action`/`target`/`attempts`/
`status` (`pending`/`done`/`failed`)/`last_error`/`detail_json`; schema v7 is forward-only and
older consoles refuse it, as with v1–v6. `console/db` enqueues one `refresh_mcp_catalogs` row
for each of six fact mutations (`upsert_mcp_server`, `delete_mcp_server`,
`set_mcp_server_allowlist`, `activate_tool`, `revoke_tool`, `save_toolhost`) in the same
transaction as the fact. Upserts, allowlist re-sets and toolhost saves enqueue conservatively even
when stored values are unchanged (idempotent materialization; deleted-catalog repair relies on
it); a missing delete or a rolled-back DB transaction enqueues nothing; a failed outbox insert
rolls the fact back. A failed server request can still leave a pending row from an intermediate
write, which the next explicit boundary resolves. Rows are never deleted in this slice (no outbox
retention/pruning). `console/repo/outbox.mbt` is the only public read/mark surface; there is no public
enqueue API. Other fact kinds/actions are not produced yet; the schema accepts arbitrary
action strings, and the reconciler marks an unknown action failed with a factual
`no reconciler handler for outbox action "<action>"` error rather than inventing a handler.

**Reconciler (first vertical slice implemented; strictly person-triggered).**
`POST /api/outbox/reconcile` (existing person bearer token; route is exact-path; `POST` only
with `405`/`Allow`) is a bounded pass (`limit` default 20, max 100) over open rows in `id ASC`
order. It groups by action; for `refresh_mcp_catalogs` it loads the effective MCP control and
materializes the global + per-session catalogs once per batch, then marks those ids done or
failed (with the factual error and `attempts += 1`); unknown actions are marked failed. It
returns `200` facts even when rows fail; only **outbox-table** read/mark failures are `500` — an
effective-control/registry load failure, catalog write failure or unknown action is a failed fact
with `200`. It is idempotent for the produced action (a clean pass with no open rows processes
nothing). It **never** adopts or rewrites a fact, never retries
a task, tool or LLM call, never auto-resumes or replays a session, never changes enablement,
grants, policy, catalog authority, MCP/tool/toolhost rows, secrets or sessions, never
starts/stops a toolhost or a launch, and never reads the host journal/checkpoint. It adds no
audit row and no model route or prompt. Startup runs the existing explicit-boundary refresh
(which can resolve open refresh rows) and then reports `pending`/`failed` counts as a warning; it
never calls the reconciler and there is no background retry loop. Future action/target variants
are not produced by this console: a manually seeded unknown-action (or unexpected target) row is
marked `failed` factually and later reconcile passes retry it; the handler key is the action only
and there is no head-of-line guarantee for such seeded rows.

**Explicit boundaries today.** MCP catalogs are derived at existing explicit boundaries
(catalog refresh after MCP/tool/toolhost mutations, startup, session creation, lease/policy
reads) and by the reconciler; a changed effective control OR an open `refresh_mcp_catalogs` row
forces an actual materialization (so a deleted/stale catalog is repaired), while an unchanged
signature with zero open rows does no file I/O. A materialization failure is warned, recorded
as a failed outbox fact, and retried at the next explicit boundary or when the person calls
`POST /api/outbox/reconcile`. The skill index, workspace diff and other derived files still
have no durable pending/failed marker; their gap remains.

**Facts API.** `GET,HEAD /api/outbox` (existing bearer auth; `GET`/`HEAD`; `405`/`Allow`
otherwise; exact-path) lists rows newest-first with `status` (default `open`; allowed
`open|pending|failed|done|all`) and `limit` (default 50, max 200), and always returns the
`summary` counts for every status. `detail` is the parsed fixed JSON object; `last_error` is
bounded factual text, no secret/credential/value/argv, and may name the failed catalog path —
visible only to the token holder. There is no UI panel yet; the API and startup warning are the
only surfaces. A fresh home has one `toolhost` outbox row at startup, materialized and marked
`done` by the existing startup refresh.

### 5. Implemented vertical slices now (Phase 1)

1. **Console continuation uses the host's durable briefing.**
   - The console's **person-triggered continuation** sets `SessionSpec.resume = true` (default
     false) in `SocketLauncher::continue_session`; the socket launcher then adds `--resume` to
     the existing session's argv. It is never set automatically after a crash, restart or
     container exit. `POST /api/sessions` always creates with `resume: false`; the K8s Pod
     manifest refuses a resume spec outright, and `Launcher::continue_session` is socket-only
     (K8s and legacy local return "not supported"). The toolhost's durable state is not a
     continuation mechanism.
   - `limes run --session <id> --resume <new task>` builds the factual recovery briefing from
     the journal/checkpoint and **includes the new task** as this run's task; a bare `--resume`
     with no task keeps the briefing as the task, as before. The original task in the briefing
     comes from the first `session.started` fact when present (falling back to `meta.json`); the
     briefing ends with `New task from the person: <task>` and the factual boundary that the
     host does not retry, replay or choose. It states started-without-finished operations as
     **unknown**, the resume count, human messages recorded as delivered, the checkpoint state
     (verified/stale, pending calls, waiting tasks) and the recent facts, with no
     "should"/"recommend"/"safe to retry" wording. `session.resumed` records the prompt
     (briefing + new task, capped at 4096 chars) as its task fact; a legacy no-journal run has
     no prior events, so it writes `session.started` with the new task instead.
   - **Legacy/missing journal:** if the session has no journal (a legacy session, or a restored
     record without durable facts), a `--resume` **with a new task** still runs that task and
     states explicitly that no durable briefing exists because no journal exists; it does not
     error or invent facts. A bare `--resume` with no task still errors ("no journal exists for
     this session; there is nothing durable to resume").
   - At Phase 1 the console itself did not read the journal/checkpoint; the host built the
     briefing. The console read model landed in the Phase 2 update (`console/durable`, above);
     continuation still passes `--resume` and the host builds the briefing.
2. **Managed toolhost durable idempotency state.**
   - The console creates `<home>/tools/state` (0700), mounts it read-write at `/state` in the
     managed `limes-toolhost` container, and sets
     `LIMES_TOOLHOST_STATE=/state/idempotency.json`. The container runs as the launcher user;
     the root bootstrap hands the state directory (and an existing regular state file) to that
     user, and rootless Podman gets `keep-id` (rootful Podman/Docker/Kiri omit it), so the
     toolhost can write its state. A running console-managed container that lacks the state
     bind/env/user is replaced rather than reused, so an older container cannot keep the state
     ephemeral.
   - The state therefore survives container recreate. It records started/finished facts only:
     `succeeded`/`failed` replay for the same key, a `started`-without-finish key is **unknown**
     and is never auto-retried. Lazy/optional toolhost start (`<home>/tools/active` empty → no
     container) and a missing image as a soft failure are unchanged; the toolhost still reads
     no DB, holds no key/compiler and never retries a call itself.
3. **`console/core` off `console/db`, with an audit sink port and layer gate.**
   - Core owns `ProviderRecord`, `McpServerRecord` and `ActiveToolRecord` domain records;
     loading DB rows and mapping them to records lives in `console/server/mcp_registry.mbt`
     over `console/repo` readers (`list_provider_records`, `list_mcp_server_records`,
     `repo/loaders.mbt` for active tools/toolhost state). Core's provider/MCP parsing and
     validation no longer take `@db.*Row`.
   - `console/core/audit.mbt` writes through an **audit sink** (`ConsoleAuditSink`, installed
     with `install_audit_sink`) at composition time; `console/server` installs the SQLite sink
     in `build_state` (since Phase 3 `repo.audit_sink()`). The sink still appends the same
     `console_audit` rows (schema-v6 `detail` included) and remains append-only. Tests install
     an in-memory sink or exercise the no-sink path (where `append` fails predictably and
     `record` warns); an append failure is reported on stderr without failing an
     already-performed action, as before.
   - `scripts/check-console-layers.sh` enforces: only `console/db` imports
     `moonbit-community/sqlite3`; `@db`/`limes/console/db` are confined to `console/db` and
     `console/repo`; `console/core` production imports no `console/db` and mentions no `@db`;
     and the server/launcher direct `@db` counts are **0** (ceiling 0/0). At Phase 1 the
     recorded baselines were **131** (server) / **28** (launcher) — the server count was up from
     121 because core's provider/MCP/active-tool DB loads moved into `mcp_registry.mbt` (+8)
     and the SQLite audit sink (+2), while core's own `@db` references went to zero; Phase 3
     then drove both to 0 through `console/repo`.
4. **Core filesystem closure (Phase 3, wave 3).** `console/core` production code is
   filesystem-free and the layer gate rejects `@fs` there. The retention sweep lives in
   `console/durable/retention.mbt` (only removes old `<home>/ephemeral/` entries; `sessions/`
   is never in scope), the usage-ledger read in `console/durable/usage_ledger.mbt` (core keeps
   the pure sum), MCP catalog writes in `console/durable/mcp_catalog.mbt` behind the
   `McpCatalogSink` port, and secret read/health in `console/durable/secrets.mbt` behind the
   `SecretReadPort` (launcher still writes/deletes values). The server installs the ports in
   `build_state`; durable modules import no core. Gates: 7 `ok` lines, 92 production files / 8
   manifests; security gate allows durable writes only for retention and MCP catalogs.
5. **Phase 4 first vertical slice: schema-v7 outbox + MCP catalog reconciler (wave 4).**
   `console/db` adds the `outbox` table/index (schema v7; v6→v7 migration preserves rows;
   fresh DB at v7; older console refuses v7) and enqueues one `refresh_mcp_catalogs` row in the
   same transaction as each of the six MCP/tool/toolhost facts (`upsert_mcp_server`,
   `delete_mcp_server`, `set_mcp_server_allowlist`, `activate_tool`, `revoke_tool`,
   `save_toolhost`); `console/repo/outbox.mbt` exposes the read/mark/count use cases (and now
   has 2 tests); `console/server/outbox.mbt` exposes `GET,HEAD /api/outbox` and the
   person-triggered `POST /api/outbox/reconcile`, and `refresh_mcp_registry` materializes when
   the effective control signature changes OR an open row exists, advancing the signature only
   after success and recording `done`/`failed` facts. Startup runs the existing explicit-
   boundary refresh (which can resolve open refresh rows) and then reports any rows still
   unresolved as a warning; it never calls the reconcile API. The reconciler writes only the
   derived MCP catalogs; it never
   changes facts/policy/grants/enablement/sessions/toolhost, retries tasks/tools/LLM or reads
   journal/checkpoint. Other cross-store writes are not outbox-backed yet; there is no outbox
   pruning and no UI. Details, tests and counts are in the wave-4 update above.
6. **Honest gaps, not silently claimed (after the wave 4 update):** the main file/blob store
   still lives in `console/launcher` (uploads, sources, workspaces, snapshots, Git seeds,
   tools, skills, human files, secret writes); `console/durable` is still API/read-model only
   (no journal UI yet); Phase 4's remainder — outbox rows for the other cross-store writes,
   outbox retention/pruning, a UI and any background/automatic reconciler retry — is pending; the
  Postgres seam and the
   target repository/runtime ports for the remaining file/store operations remain Phase 3;
   `session.db`/`usage.db` and Postgres remain
   [ADR 0032](0032-sqlite-wal-control-plane-store.md) Phase 2/3. Phase 1's own gaps —
   `console/durable` absent, server/launcher calling `@db` within the baseline, no
   journal/checkpoint read model — were closed by the updates above.

### 6. Phases

| phase | scope | status |
|---|---|---|
| **Phase 1 — this change** | slices in §5: console continuation via host `--resume`; managed toolhost durable state; core off `@db` + audit sink port + domain records; layer gate; this ADR + ownership matrix | implemented |
| **Phase 2 — durable adapter** | create `console/durable` in MoonBit: read-only durable-fact read model over host-owned journal/checkpoint/transcript (summary, verification, facts) for console API/UI; move file-store ownership out of `console/launcher` so the launcher is runtime-only; keep secret values in the console secret store (launcher writes; durable may read behind a port); no auto-resume; a toolhost-state projection is not part of this phase | **partial** — read model + `GET /api/sessions/{id}/journal` (2026-12-27); wave 3 adds durable catalog/retention/usage-ledger/secret-read adapters; the main file/blob store (uploads/sources/workspaces/snapshots/Git/tools/skills/human files and secret writes) still lives in `console/launcher`; no UI |
| **Phase 3 — ports everywhere** | burn down the server/launcher `@db` baselines to zero behind adapter APIs, and extract the repository/durable/runtime ports into core; composition-only DB wiring; move core's filesystem access behind ports; align the adapter seam with [ADR 0032](0032-sqlite-wal-control-plane-store.md) Phase 3 (Postgres) | **partial** — `@db` burn-down via `console/repo` (0/0); **core filesystem access closed** (audit/catalog/secret-read ports + durable retention/usage/catalog/secret adapters; core `@fs`-free gate); target repository/runtime ports for the remaining file/store operations and the Postgres seam stay pending |
| **Phase 4 — outbox + reconciler** | durable-first protocol; `console.db` schema **v7** outbox table; reconciler that reports pending/failed and retries only host-owned storage writes; visible pending/failed state; no policy/task/tool/LLM actions | **partial — first vertical slice** (2026-12-27, wave 4): schema v7 `outbox`, same-transaction enqueue for the six MCP/tool/toolhost facts, explicit-boundary materialization + marking, person-triggered `POST /api/outbox/reconcile`, `GET,HEAD /api/outbox` facts, startup explicit-boundary materialization + report (no background/automatic reconciler); **remaining:** outbox rows for other cross-store writes, outbox pruning, UI, background/automatic reconciler retry; no auto-adopt/auto-resume/replay |

`session.db`/`usage.db` (ADR 0032 Phase 2) and Postgres/multi-node (ADR 0032 Phase 3) stay
trigger-based and are not folded into the phases above; when they land, the host and gateway
remain their writers and the console reaches them only through read models/ports.

## Freehand check

- **What stays with the model.** The task; whether to continue at all; what to inspect,
  retry, ask about or stop after reading the recovery briefing; what to make of an **unknown**
  operation; which facts/files/skills to read; its own memory. The briefing is input, never an
  instruction.
- **What the environment enforces.** One owner per fact, single console writer, the layer gate
  (SQLite/`@db`, core filesystem-free, server/launcher 0/0), DB/durable mounts and
  permissions, secrets outside the DB/durable stores (values read only by the durable
  secret-read adapter for core/server leases and the person-triggered discovery probe), the
  toolhost's no-DB/no-key boundary, and the durable-state mount survive the toolhost
  container. The wave-4 outbox/reconciler is explicit-boundary/person-triggered storage
  maintenance for the derived MCP catalogs only: the DB records the pending fact in the same
  transaction; the startup explicit boundary may materialize catalogs and resolve open refresh
  rows, then reports any rows still unresolved; the person calls the reconcile API; there is
  no background loop or automatic reconciler. The environment records and displays facts; it
  does not choose the next action.
- **Facts versus policy.** Recorded facts are observations: started/finished/unknown, resume
  count, pending calls, waiting tasks, human messages delivered, checkpoint verified/stale,
  toolhost call outcomes, launch/audit rows, and outbox row status (`pending`/`failed`/`done`),
  `attempts`, bounded `last_error` and the fixed reason detail. There is no `replaySafe`/retry
  classification, no advice, no ranking, no automatic next action. Derived files are projections
  at explicit boundaries or by the person-triggered reconciler, never authority.
- **What the model can see.** Its task and the factual recovery briefing/journal facts
  (`limes journal`/`--summary`), its workspace, transcript and mounted inputs, and derived
  catalogs/skill index at explicit boundaries. No outbox row or `last_error` is exposed
  through a model route, prompt, tool, capability or catalog: the outbox API is person-token
  only and adds no new mount. Locally the agent gets `<home>` read-only at `/state`;
  `console.db` is `0600` there, so its readability follows the existing uid/permissions and
  mount boundary (ADR 0032), not an outbox-specific gate. The agent never gets secret values,
  audit internals, outbox/reconciler internals or host paths from the outbox; `last_error` may
  name the failed catalog path and is visible only to the person-token API/console log. The
  HTTP journal route (`GET /api/sessions/{id}/journal`) and the outbox API are token-holder
  APIs, **not model routes or prompts**: they add no model-visible instruction and no
  tool-plane capability.
- **Explicit guardrails (rejections).**
  - The reconciler never auto-adopts, rewrites or invents facts, never auto-retries a
    task/tool/LLM call, never auto-resumes, and never changes policy, enablement, grants or
    catalog authority. The startup explicit boundary materializes idempotent derived catalogs
    and may resolve open refresh rows; it is not a background retry loop and retries no task,
    tool, LLM or session action.
  - The outbox retries **only host-owned storage writes** (idempotent file/projection
    materialization), never task, tool or LLM calls and never external side effects; it is not
    an exactly-once mechanism for arbitrary APIs.
  - No auto-resume, auto-retry or replay of a session or operation; a started-without-finished
    operation stays **unknown**; the host/console do not decide it failed or succeeded. The
    wave-4 reconciler is **person-triggered** (`POST /api/outbox/reconcile`) and retries only
    idempotent host-owned derived-catalog writes; the startup explicit boundary may materialize
    derived catalogs and resolve open refresh rows, then reports any rows still unresolved;
    there is no background retry loop or automatic reconciler, and nothing retries a
    task/tool/LLM call or resumes/replays a session. Other cross-store writes have no outbox
    rows yet.
  - No auto-enable/disable, auto-grant, auto-revoke or auto-capture; a person confirms grants,
    enables/disables, and repairs; the model cannot edit durable facts, registry rows, grants or
    the DB.
  - Derived files are materialized only at explicit boundaries or by the person-triggered
    reconciler; outbox rows record `pending`/`failed`/`done` facts for the MCP catalog projection
    and are never silently reported as current; `last_error` is bounded factual text with no
    secret/credential/value/argv and is exposed only to the person-token API/console log; a
    derived file never becomes a second source of truth. Other projections still have no
    durable pending marker (stated debt).
  - Toolhost durable state preserves only started/finished call facts; it never auto-retries an
    unknown outcome and is not a task queue.
  - The journal read API is **read-only facts for the token holder**: no model route or prompt,
    no writes/repair, no audit row, no retry/replay/resume, no advice or recommendation wording,
    and no policy derived from a `stale` checkpoint or an `unknown` start.
  - `console/repo` carries **no task/model policy**: HTTP/domain validation stays in
    core/server/launcher; persistence is DB mapping, use-case transactions and consistency
    guards (for example the guarded MCP discovery save) plus the outbox read/mark use cases;
    the repository does no filesystem writes, process spawn, network or secret/key handling.
    There is no public enqueue API: outbox rows are written only by `console/db` inside the
    fact's transaction; the reconciler itself is server/composition behavior, not repository
    policy.
  - `console/core` performs no filesystem I/O: policy, validation, records and ports only.
    `console/durable` writes only the derived MCP catalogs and removal of old ephemeral
    copies (plus future durable file-store operations), reads the host journal/usage/secret
    facts read-only as the read model/adapters, never writes or repairs journal/checkpoint
    facts, never spawns, and never auto-adopts/resumes/retries. Secret values are never
    logged, put in DB/durable JSON, argv or catalogs.
  - Secrets stay out of `console.db` and durable JSON; the DB stays out of the agent's write
    reach; the DB is not a task queue, planner or scheduler.

## Non-goals

- A workflow/replay engine, durable execution like Temporal/DBOS/Inngest, a scheduler, queue or
  worker fleet; the DB as a task queue, planner or claim system.
- Automatic recovery, adoption, reconciliation of decisions, auto-resume/retry/replay, or
  host-side compaction.
- Distributed transactions/two-phase commit across stores; shared WAL between processes; a
  second console writer or multi-replica SQLite.
- `session.db`/`usage.db` in this change; Postgres/multi-node/HA (ADR 0032 Phase 2/3).
- Secrets, provider keys or Git tokens in the DB or durable JSON; encryption at rest; per-user
  RBAC.
- K8s toolhost lifecycle/skill delivery (ADR 0035 follow-up) and any K8s-specific
  outbox/reconciler resource (the generic outbox/API works wherever the console runs).
- Creating `console/durable` in Phase 1 (it was created later the same day as a read-only read
  model — see the Update above; the file-store half is still pending), outbox rows for
  cross-store writes beyond MCP catalog projections, outbox pruning, automatic retries, or a
  browser durable/outbox view (API + startup warning only in wave 4).
- Changing the WIT contract/five imports; moving recall or policy into the kernel.

## Backup and restore

The durable layering changes the backup set by one item and keeps the rest of
[ADR 0032](0032-sqlite-wal-control-plane-store.md)'s rules:

- **New:** back up `<home>/tools/state/` (managed toolhost idempotency) with `<home>/tools/`
  (candidates + active); a restored `tools/` without `tools/state` loses idempotency history
  (a key may then be treated as new — unknown is not reconstructed), and `tools/state` without
  `tools/` keeps facts about tools that are no longer served. Restore both together and with the
  DB.
- **Journal/checkpoint read model (Phase 2 update):** `console/durable` is read-only and adds
  no backup item — the facts are the existing `sessions/<id>/` journal, checkpoint and
  transcript; a restored session missing its journal reads as `available:false` with a
  warning, never invented or repaired.
- **Unchanged set:** `console.db` (+ `-wal`/`-shm`; `.backup`/`VACUUM INTO` or stop-and-copy),
  the console secret store, snapshots `files/`, uploads staging, `workspaces/` seeds (incl.
  `.git`), `tools/`, `skills/`, the human channel, `sessions/<id>/` (journal, checkpoint,
  transcript, record) and `audit/usage.jsonl`. Pushed branches live in the remote; `git.token`
  is a separate config secret.
- **Restore is a person action with the console stopped.** Starting/restoring never runs an
  automatic reconcile, adopt, resume or retry. A toolhost started against restored state only
  reads its facts file; a session continues only when the person invokes continuation.
- **Partial restores stay visibly incomplete.** A DB restored without the secret store or the
  matching files leaves missing credentials/projections reported (clear lease/catalog errors,
  `credential_health`, missing files); nothing is silently recreated. Journal/checkpoint facts
  absent from a restored session directory stay unknown/absent rather than invented.
- **Outbox (wave 4 first slice).** Outbox rows live in `console.db`, so they are backed up and
  restored with the DB (schema v7); no separate file needs copying and rows are not pruned yet.
  Restored pending/failed rows are handled only by the existing explicit-boundary startup
  refresh (idempotent MCP catalog materialization) and by the person-triggered
  `POST /api/outbox/reconcile`; a row that still cannot materialize stays failed and is reported
  at startup as a warning. Nothing is silently adopted or rewritten, and no task/session is
  retried. A restored DB at v7 is refused by an older console (no downgrade).

## K8s, Windows and parked notes

- **K8s stays local-first and single-node** for the console DB (ADR 0032 Phase 1): `console.db`
  on the console's own `/state` PVC; session records, journal and checkpoints on the shared
  session-records claim (or the session's own volume); snapshots/tools/skills on the console
  state PVC; secret values on `limes-console-secrets` PVC. The read-only journal API reads
  `sessions/<id>/` through the same console mounts as the rest of the session views; it adds
  no K8s manifest, PVC or env.
- **K8s continuation is unsupported and passes no `--resume`** (no socket soft-stop; a Pod is
  its own lifecycle). The console-managed toolhost and its `<home>/tools/state` mount are
  **local socket only**; the K8s toolhost stays the separately applied
  `deploy/toolhost-k8s.example.yaml` Deployment/Service and its state path/env is the
  deployer's choice. No new K8s manifest/PVC is added for durable state in this change.
- **Outbox on K8s (wave 4).** No K8s manifest, PVC or env is added: outbox rows live in
  `console.db` on the console's own `/state` PVC; the MCP catalog projection and the
  person-token outbox API/reconciler work wherever the console runs (same single replica). A
  restored pending row is handled only by the existing explicit-boundary startup refresh and
  the person-triggered reconcile API; a row that still cannot materialize stays failed and is
  reported at startup, never auto-adopted. K8s toolhost lifecycle and skill delivery remain
  parked for a later ADR
  ([ADR 0035](0035-person-console-registries-and-toolhost.md) update); any `console/durable`
  K8s wiring waits for that; multi-node/HA remains Phase 3 Postgres.
- **Windows/Kiri and macOS** use the same local socket path and mounts; the toolhost state
  directory is inside `<home>/tools/` on the same ext4/Kiri volume or Docker volume as the
  rest of the state, so it survives container recreate on those hosts as long as the state
  root is persistent.

## Alternatives considered

- **Put every fact in one SQLite database (journal, transcript, usage ledger, files).**
  Rejected: it mixes trust domains and writers (agent-writable session record, gateway ledger,
  console control plane), makes one file the cross-process contention point, and conflicts
  with the model-owned transcript and the file-based readers ([ADR 0032](0032-sqlite-wal-control-plane-store.md)).
- **Let the console parse/verify the journal and auto-resume from it.** Rejected: replay is
  not valid for an LLM loop; recovery is a factual briefing and an explicit person/model
  decision ([ADR 0020](0020-durable-session-journal.md),
  [ADR 0025](0025-durable-facts-from-mainstream-engines.md)). A read-only console read model
  (Phase 2) is visibility, not recovery.
- **Reconcile by adopting whatever is on disk (auto-adopt) or running a background/automatic
  retry loop across cross-store writes.** Rejected: it would make a store or file the
  decision-maker, hide failures as success, and let a crash loop become automatic behavior.
  Wave 4 records pending/failed and retries only idempotent host-owned MCP catalog writes at an
  explicit boundary (including the existing startup refresh) or on a person-triggered pass;
  startup reports any rows still unresolved, and there is no background retry loop or automatic
  reconciler.
- **A DB-backed queue/outbox that drives launches, tool calls or model calls.** Rejected:
  the DB is not a scheduler or task queue; the outbox is only for host-owned storage
  projections, and sessions are started/continued by people or the model's actions, never by
  a reconciler.
- **Move the file store to `console/db`/SQLite blobs.** Rejected: SQLite is a poor blob store
  at these sizes; bytes belong in files and independent readers ([ADR 0032](0032-sqlite-wal-control-plane-store.md)).
- **Keep direct `@db` calls in core/server/launcher "because it is simpler".** Rejected: it
  couples domain, transport and runtime to one SQL row shape, blocks the Phase 3 adapter swap
  and made the boundary unauditable; the ratcheted gate makes the remaining debt explicit.
- **Keep the managed toolhost ephemeral and re-create on each restart.** Rejected: the
  idempotency record is exactly the fact a recreated container needs; mounting
  `<home>/tools/state` costs no new authority and does not add auto-retry.

## Consequences and limits

- The durable facts now drive console continuation; the model receives the same factual
  briefing the terminal path gets, plus the new task, and still decides.
- Managed toolhost idempotency survives container recreate; a key is no longer silently
  forgotten (or replayed as new) merely because the container was recreated.
- The core no longer imports the SQLite adapter or performs filesystem I/O; gates keep it
  that way (no `@db`/`@fs` in production core), the direct `@db` counts in
  `console/server`/`console/launcher` are **0** since `console/repo` (Phase 3), and
  `@db`/`limes/console/db` appear only in `console/db` and `console/repo` (plus test-only
  manifest blocks). Retention, MCP catalogs, usage-ledger read and secret read/health now go
  through `console/durable` (behind core ports where core needs them); the main file store
  and secret writes still live in `console/launcher` until the remaining Phase 2 work.
- Host journal/checkpoint facts are now readable by the token holder through
  `GET /api/sessions/{id}/journal` (read-only, API-only; no UI, no decisions, no audit row).
  A `stale` checkpoint or an `unknown` start is displayed as a fact and never acted on.
- The derived MCP catalog projection now has a durable pending/failed marker: an MCP
  server/tool/toolhost mutation commits its outbox row with the fact; explicit boundaries and
  the person-triggered reconciler materialize and mark it, and startup's existing explicit-
  boundary refresh can resolve open refresh rows before reporting any that remain. A crash
  between the DB fact and the catalog write no longer loses the pending state for this
  projection; a failed write is visible with its last error and is retried only on an explicit
  boundary (including startup) or person action. No background loop or automatic reconciler
  exists. The other projections (skill index, workspace diff, snapshots,
  seeds, human files, tool artifacts) still have no outbox row, so a crash between DB and file
  steps can still leave them missing/stale; the gap is stated in
  [limitations](../limitations.md) rather than claimed closed. Outbox rows are not pruned yet
  and there is no outbox UI or background/automatic reconciler retry. Pre-existing cross-store
  rollback gaps outside the catalog projection (for example tool revoke removes the active dir
  before the DB revoke, and toolhost start/stop acts before persisting the row) remain; the
  outbox does not cover them.
- Remaining follow-up phases with named debt: main file-store extraction out of
  `console/launcher` and a journal UI (Phase 2); target repository/runtime ports for the
  remaining file/store operations and the Postgres seam (Phase 3); the rest of Phase 4
  (outbox rows for other cross-store writes, outbox pruning, UI, background/automatic reconciler
  retry); pre-existing cross-store rollback gaps outside the MCP catalog projection remain.
- No new process, no new DB, no new WIT import, no change to secret boundaries, and the DB moves
  to schema v7 (outbox table/index only; older consoles refuse it). The cost is two new MoonBit
  packages (`console/repo`, `console/durable`), the layer/security gates, durable file adapters
  and core ports, the outbox/reconciler code/API/tests, new docs/ownership rules and tests for
  the implemented slices. MoonBit tests total **831** (console **542**: src 98, server **95**,
  core 66, launcher 156, session 41, db **57**, repo **2**, durable 27; wasm 116, js 111,
  native **604**); shell checks **1931**; layer gate 7 `ok` lines, **95 production files / 8
  manifests**.

## Open questions

- **Phase 2 remainder (partially resolved):** the read model now exposes journal/checkpoint/
  transcript facts and a `GET`-only API; still open are whether/how to project toolhost state
  or the usage ledger, a UI for the facts, and how the file store is split from the runtime
  adapter without changing the audited write allow-list silently.
- **Phase 4 outbox contract (partially resolved in wave 4):** the schema-v7 table shape, the
  first action (`refresh_mcp_catalogs`) and its six enqueue sites, the explicit-boundary +
  person-triggered reconcile flow, the facts API and the startup report are implemented. Still
  open: which other cross-store projections get outbox rows and actions (and their idempotent
  handlers), whether/when done rows are pruned, how a UI shows pending/failed rows without
  becoming advice, and whether any background/automatic reconciler retry is ever justified
  (today: none; startup/explicit boundaries materialize idempotent catalogs and the reconcile API
  is person-triggered); unknown or unexpected-target actions are failed facts, not silently
  handled.
- **Phase 3 remainder:** the order to move the remaining file/store operations behind core
  ports (main file store still in `console/launcher`) and how the Postgres adapter (ADR 0032
  Phase 3) fits the same ports without a second source of truth. The server/launcher `@db`
  burn-down and core's filesystem access are done.
- **Backup tooling:** whether a first-party `limes-console db` inspect/backup command (ADR 0032
  open question) should also cover `tools/state` and Phase 4 outbox rows.
