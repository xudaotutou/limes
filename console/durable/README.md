# console/durable — durable read model, file adapters and secret/tool stores (ADR 0037)

Durable facts and file adapters for the console (Phase 2 read model, Phase 3 core-filesystem
closure, Phase 2a wave 5 and the wave-6 active-dir projection of
[ADR 0037](../../docs/adr/0037-durable-and-sqlite-layers.md)),
plus the target home for the console's remaining file/blob store. It imports no `console/core`,
no `console/repo` and no `console/db`; the server maps its catalog and secret-read operations
onto core's ports at composition time.

## Read-only facts model + `GET /api/sessions/{id}/journal`

`sha256.mbt` + `journal.mbt` (13 tests) read the host-owned files under
`<home>/sessions/<id>/`:

- `journal.jsonl` — append-only hash-chained events (`ts`, `seq`, `kind`, `data`, `prev`, `hash`, `v`);
- `checkpoints/latest.json` — `journalSeq`, `transcriptSha256`, and optionally `transcriptBytes`,
  `writtenAt`, `resumeCount`, `pendingCalls`, `waitingTasks`, `inboxOffset`;
- `memory/transcript.json` — the model-owned file the checkpoint digest covers.

`read_session_journal(home, id, max_events? = 200)` returns `SessionJournalFacts`:

- tolerant line parsing: malformed lines are warnings and earlier events stay readable;
- SHA-256 hash-chain verification (`verified`/`broken`/`absent`/`unreadable`, with the first
  failing line and valid-record count);
- summary over the **whole** journal: `event_count`, `returned_event_count`,
  `events_truncated`, `first_seq`/`last_seq`, `resume_count`, sorted `kinds`, `unknown` started
  operations (a `task.*` start is resolved by a matching `task.finished` task id), human
  message count, task counts, wait-state counts, waiting task ids;
- checkpoint state: `missing` / `invalid` / `stale` (transcript digest mismatch, or
  `journalSeq` ahead of the journal) / `verified` (digest matches and `journalSeq` is not past
  the journal). A **lagging** checkpoint whose digest matches stays `verified` with a non-zero
  `events_after_checkpoint`; the gap is reported, not hidden. No state is repaired or adopted;
- `events` returns the newest `max_events` valid events (default `MAX_RETURNED_EVENTS = 200`;
  `0` returns none), oldest first, with the host's raw JSON preserved; `summary` and
  `checkpoint` always cover the whole journal;
- `warnings` states factual anomalies (no journal/session dir, malformed line, unsupported
  schema version, broken chain, digest compared against an empty transcript).

`console/server/durable_facts.mbt` exposes it as **`GET /api/sessions/{id}/journal`**:
GET only (`405 Allow: GET` for other verbs incl. `HEAD`), auth `401` before `405`/`404`, a
malformed/traversal id `400` before any filesystem read, the same `404` as `/events` for an
unknown session, and `200 {session, available, events, summary, checkpoint, warnings}`. A
launch-only record with no local session directory reads as `available:false`; a known session
directory without `meta.json` is still readable. The route writes nothing, repairs nothing,
records **no audit row**, returns no token and has no model route or prompt. Raw event objects
are returned as read (`ts`/`seq`/`kind`/`data`/`prev`/`hash`/`v`, integer spelling preserved).

## File adapters (Phase 3 core filesystem closure + Phase 2a wave 5)

Core keeps policy, validation and records and holds three composition-installed ports
(`ConsoleAuditSink`, `McpCatalogSink`, `SecretReadPort`). The filesystem work behind the latter
two lives here; `console/server` installs both durable-backed ports in `build_state`. Wave 5
adds the full console secret store (write/delete on top of the read/health port) and the
model-proposed tool artifact store, both moved out of `console/launcher`.

- **Retention (`retention.mbt`, 6 tests).** The moved sweep: `EPHEMERAL_DIR`, `DAY_SECONDS`,
  `RETENTION_INTERVAL_SECS`, `PruneCandidate`, `PruneReport`, `cutoff_for`, `candidates`,
  `prune`, `log_report`, `run_periodically`, `now_seconds`, `utf8_byte_compare`. It removes
  only `<home>/ephemeral/*` (never reads or removes `sessions/`), builds every path below
  `ephemeral/`, unlinks symlinks instead of following them, and sorts candidates in UTF-8 byte
  order. `console/server`'s retention handlers call it and `console/src/main` runs
  `run_periodically`; the security gate's retention-only-ephemeral rule checks this module.
- **Usage ledger (`usage_ledger.mbt`, 3 tests).** `read_usage_ledger(path)` returns the ledger
  text: a missing path (including a broken symlink) is `Ok("")`, an unreadable path is a
  Rust-style `<strerror> (os error <errno>)` error, invalid UTF-8 reports `stream did not
  contain valid UTF-8`. `console/core/quota.mbt` keeps only the pure `sum_spend`/`sum_spend_text`,
  and `console/server` composes the read with the sum for `LIMES_MAX_SPEND_USD_PER_OWNER`.
- **MCP catalogs (`mcp_catalog.mbt`, 3 tests).** `mcp_catalog_sink()` writes
  `<home>/mcp/catalog.json` and `<home>/mcp/catalogs/<session>.json` (creating directories
  recursively with the pre-port error shapes) and lists raw session-id candidates from the
  catalog and session directories. Core owns the catalog shape, enable rule, session-id
  validation and rewrite set; `console/server` maps this value onto core's `McpCatalogSink`.
  Catalog writes, retention, the secret store, the tool artifact store and the active-dir sync
  are the durable writes (the outbox tracks two projections: these catalogs and the tool active dirs);
  they are discovery data (the gateway's
  lease/policy remains authoritative). Wave 4 makes this derived catalog store outbox-backed:
  `console/server` materializes the files at explicit boundaries (including startup) when
  effective control changes or an open `refresh_mcp_catalogs` outbox row exists (so an enqueued
  change always gets an actual idempotent write), and its person-triggered reconciler retries
  that catalog write alongside the active-dir sync. The global and per-session writes are both attempted by the server;
  a partial failure (one file written, the other not) is possible, catalogs are non-authoritative,
  and the server leaves its signature unadvanced and rows failed so the next boundary/reconcile
  repairs — the adapter never claims atomic rollback across catalog files. The adapter itself
  still only performs the write through core's port; it holds no outbox logic, DB, or retry loop.
- **Secret store (`secrets.mbt`, 6 tests).** The sole owner of the console secret store's value
  files (ADR 0037 Phase 3 read/health + Phase 2a wave 5 write/delete). `secret_read_sync`/
  `secret_health` read the value files without following symlinks, refusing non-regular files;
  no secret value ever appears in an error sentence, and the stable missing/invalid-id/symlink/
  non-regular/no-dir errors omit the secret-file path (some underlying `x/fs` read errors may
  include the operation path, and secret-directory setup errors quote `<secrets_dir>`);
  `console/server`
  installs them as core's `SecretReadPort`, and values go only to the core/server lease and
  discovery path (health reports usability only) and are never logged, stored in the DB or
  passed in argv. The moved write/delete side is `pub let secret_id_prefix`/`secret_id_length`,
  `pub fn is_secret_id`, `pub async fn secret_write`/`secret_delete`: exact value bytes (no
  trailing newline), private `.tmp` `0600` + chmod + atomic rename replace with cleanup on
  failure, directory `0700` (created/tightened; symlink/non-directory refused), invalid ids
  refused before any path is formed, delete idempotent and unlinking a symlink without following
  it; no secret value appears in an error sentence, and the stable missing/invalid-id/symlink/
  non-regular/no-dir errors (and idempotent missing delete, which returns `Ok`) omit the
  secret-file path — some underlying `x/fs` errors on read/write/chmod/rename/delete may include
  the operation path, and secret-directory setup errors quote `<secrets_dir>`.
  Async calls use the `@afs` alias
  (`moonbitlang/core/async/fs`); sync read/health stays on `x/fs`. `console/launcher/secrets.mbt`
  and its tests are deleted; the launcher's unused async `secret_read` is gone;
  `console/server/registries.mbt` calls `@durable.is_secret_id`/`secret_write`/`secret_delete`.
  Durable is the only production secret-value reader/writer: writes happen only from the
  person-authenticated registry API, reads only through core's `SecretReadPort`; no core/repo/DB
  import, no spawn.
- **Tool artifact store (`tools.mbt`, 11 tests).** Moved from `console/launcher/tools.mbt` in
  wave 5 with private copies of the pure launcher helpers: manifest validation plus the
  host-owned candidate/active store under `<home>/tools/`. Public names are preserved
  (`tool_id_prefix`, `tool_build_id_prefix`, `capability_grant_id_prefix`, `ToolManifest`,
  `ToolProposalArtifact`, `valid_tool_name`, `valid_tool_entry`, `canonical_tool_json`,
  `permissions_empty`, `parse_tool_manifest`, `tool_candidate_dir`, `tool_active_dir`,
  `tools_active_nonempty`, `tool_candidate_relative_dir`, `read_tool_proposal`,
  `store_tool_candidate`, `remove_tool_candidate`, `materialize_active_tool`,
  `remove_active_tool`). Wave 6 adds `ToolActiveSpec`, `read_tool_candidate_artifact` (validated
  candidate read: id `tl_`+24 hex, lstat chain no symlinks, real candidate roots, regular/
  size-capped manifest valid UTF-8 parsed, regular non-empty size-capped entry, wasm SHA-256
  matching the manifest; writes nothing; used by operator grant instead of a server `@fs`
  reader) and `sync_active_tools(home, specs)` — a **full idempotent sync** of
  `<home>/tools/active/`: names and duplicate name/id validated up front (tool-id format is
  checked when the candidate is read); every entry not in the desired set removed first
  (revoked/stale/orphan files and hidden `.tmp-*`/`.old-*`, symlinks unlinked never followed);
  desired tools materialized from candidates via the existing atomic `0755`/`0644` replacement,
  **requiring each candidate manifest `name` to equal the desired active name** (mismatch is a
  per-tool error — `candidate manifest names tool "x", not the desired active tool name "y"` —
  with last-good preserved and other tools proceeding);
  per-tool errors joined (`could not materialize active tool "name": ...`), other tools
  proceed, and an existing last-good active dir for a failed tool is preserved; symlinked/
  non-directory roots refused; empty specs create no `tools/`/`active` dirs (or empty an
  existing active root); candidates never deleted; no DB/toolhost/policy action. Behavior,
  error text, `0755`/`0644` modes, layout, symlink/path/digest/
  size checks and `.tmp`/`.old` atomic active replacement are unchanged; async fs uses `@afs`;
  hidden staging is excluded from `tools_active_nonempty`. Files are written only at explicit
  validated boundaries (proposal store, auto/person activation, DB-first revoke, startup/reconciler
  full sync); the model cannot write the store and the toolhost reads `<home>/tools/active`
  read-only. Durable imports no core, no repo, no DB and spawns nothing in production
  (`async/process` is test-only for `stat -c %a` mode checks). Tool manifest validation now lives
  here rather than core (target-placement debt). **Active dirs are the second outbox-backed
  projection (`sync_tool_active`, target `tools/active`; schema stays v7):** DB active rows decide
  the desired set; candidates are authority for artifact bytes; active dirs are derived/
  non-authoritative; last-good preserved on per-tool failure. **Residual risks:** a persistently
  failing revoked active-dir removal can leave a stale dir a hot-reloading toolhost may still
  serve until a boundary/reconcile succeeds; last-good active bytes can still be served while a
  candidate read fails; `lstat` errors other than not-found are treated as `Unknown`/absent
  (host-FS EACCES/EIO edge; a sync could mark done with inaccessible remnants); a failed startup
  sync does not block the existing lazy toolhost start; candidate read is lstat-then-read
  (host-tamper TOCTOU); the toolhost scans hidden/symlinked entries (pre-existing); the
  pre-existing toolhost start/stop-before-row gap remains outside the outbox. Serialization of
  active-dir mutations/syncs (`tool_active_lock`) and DB-derived activation rollback live in
  `console/server`, not here.

## Still pending (file-store home)

The **remaining main** file/blob store is **still in `console/launcher`** (`files.mbt` incl.
`artifact_manifest.mbt`, `human_files.mbt`, `git.mbt`, `skills.mbt`, plus `toolhost.mbt`
lifecycle) and migrating it here is the remaining Phase 2 work — wave 5 moved the secret store
and tool artifact store, so Phase 2 is not complete; the target
repository/runtime/durable ports for the remaining file/store operations and the Postgres seam
are Phase 3 debt. The read
model projects journal/checkpoint/transcript only; it does not project the gateway usage ledger
or the toolhost idempotency state, and there is no browser journal UI yet (API only). ADR 0037
Phase 4 is **partial (Phase 4a/4b)**: the schema-v7 outbox and explicit person-triggered
reconciler cover two derived projections — MCP catalogs (`refresh_mcp_catalogs`) and tool active
dirs (`sync_tool_active`). Other cross-store writes (file
seeds/uploads/workspaces/snapshot blobs, human files, Git seeds, skills bytes/enable state) still use
explicit-boundary materialization plus
rollback-on-known-error without outbox rows; tool manifest validation sits here rather than core;
the pre-existing toolhost start/stop-before-row gap remains, and a persistently failing revoked
active-dir removal is a stale-dir residual risk (retried when a boundary/reconcile succeeds; if it
keeps failing, startup sync also fails and the lazy rule may still see it); last-good active bytes
can still be served while a candidate read fails; `lstat` non-not-found errors are treated as
`Unknown`/absent (EACCES/EIO edge); a failed startup sync does not block the lazy rule; candidate
read is lstat-then-read (TOCTOU); the toolhost scans hidden/symlinked entries (pre-existing);
active-dir work is serialized by the server's process-local `tool_active_lock` only (one console
process per home; no cross-process lock);
there is no outbox pruning/retention, no UI panel
for outbox/reconciler (API, startup explicit boundaries + warning only) and no background loop or automatic
reconciler: startup explicit boundaries (in `console/server`) sync active dirs **before** the
existing lazy toolhost rule, materialize the idempotent catalogs and may resolve open rows for
both actions, then warn about the rest; the person
triggers `POST /api/outbox/reconcile`, and nothing retries a task/tool/LLM/session call.

## Rules

- core keeps the policy/validation/records; this package owns the file adapters (including the
  full secret store and the tool artifact store), the secret-value custody and the read model;
  catalog/retention writes, the active-dir sync and the secret/tool writes are explicit-boundary durable maintenance
  (catalog writes and active-dir sync also driven by open outbox rows and the person-triggered reconciler),
  not policy, advice, auto-repair or automatic retry;
- durable facts are facts: no retry, replay, auto-resume, auto-enable/disable/grant,
  auto-adopt, repair or policy/advice wording (ADR 0037 Freehand check); a stale checkpoint or
  an unknown start is displayed as a fact and never acted on;
- no `@db`/SQLite imports, no core or repo import, no production process spawn (test-only
  `async/process` for mode checks), no provider-key field naming; async fs uses `@afs`, sync
  read/health uses `x/fs`;
- the journal/checkpoint/transcript read model never mutates: every file is opened for reading
  only, nothing is created, renamed or rewritten; retention removes only old `ephemeral/`
  entries; catalog writes touch only `<home>/mcp`; `secrets.mbt` is the sole production
  secret-value reader/writer (person-authenticated registry writes, core-port/discovery reads)
  and never logs, stores in the DB or passes values in argv; `tools.mbt` writes candidates and the
  derived `<home>/tools/active/` projection only at explicit validated boundaries (sync never
  deletes candidates or touches policy/DB/toolhost) and never touches `console.db`.
