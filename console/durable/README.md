# console/durable — durable read model, file adapters and file-store home (ADR 0037)

Durable facts and file adapters for the console (Phase 2 read model + Phase 3 core-filesystem
closure of [ADR 0037](../../docs/adr/0037-durable-and-sqlite-layers.md)), plus the target home
for the console's remaining file/blob store. It imports no `console/core`; the server maps its
catalog and secret-read operations onto core's ports at composition time.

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

## File adapters (Phase 3 core filesystem closure)

Core keeps policy, validation and records and holds three composition-installed ports
(`ConsoleAuditSink`, `McpCatalogSink`, `SecretReadPort`). The filesystem work behind the latter
two lives here; `console/server` installs both durable-backed ports in `build_state`.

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
  These are the only durable writes besides retention; they are discovery data (the gateway's
  lease/policy remains authoritative). Wave 4 makes this derived catalog store outbox-backed:
  `console/server` materializes the files at explicit boundaries (including startup) when
  effective control changes or an open `refresh_mcp_catalogs` outbox row exists (so an enqueued
  change always gets an actual idempotent write), and its person-triggered reconciler retries
  only this catalog write. The global and per-session writes are both attempted by the server;
  a partial failure (one file written, the other not) is possible, catalogs are non-authoritative,
  and the server leaves its signature unadvanced and rows failed so the next boundary/reconcile
  repairs — the adapter never claims atomic rollback across catalog files. The adapter itself
  still only performs the write through core's port; it holds no outbox logic, DB, or retry loop.
- **Secret read/health (`secrets.mbt`, 2 tests).** `secret_read_sync`/`secret_health` read the
  console secret store's value files without following symlinks, refusing non-regular files and
  never putting the value or a filesystem path in an error sentence. `console/server` installs
  them as core's `SecretReadPort`; values go only to the core/server lease and discovery path
  (health reports usability only) and are never logged, stored in the DB or passed in argv. The
  write/delete side stays in `console/launcher/secrets.mbt`.

## Still pending (file-store home)

The **main** file/blob store is **still in `console/launcher`** (`files.mbt`,
`human_files.mbt`, `artifact_manifest.mbt`, `git.mbt`, `tools.mbt`, `secrets.mbt` writes,
`skills.mbt`, `toolhost.mbt`) and migrating it here is the remaining Phase 2 work; the target
repository/runtime/durable ports for the remaining file/store operations and the Postgres seam
are Phase 3 debt. The read
model projects journal/checkpoint/transcript only; it does not project the gateway usage ledger
or the toolhost idempotency state, and there is no browser journal UI yet (API only). ADR 0037
Phase 4 is only a **first vertical slice**: the schema-v7 outbox and explicit person-triggered
reconciler cover derived MCP catalog projections only. Other cross-store writes (file
seeds/uploads/workspaces/snapshot blobs, human files, Git seeds, skills staging/index, tool
artifact/candidate/active directories) still use explicit-boundary materialization plus
rollback-on-known-error without outbox rows; there is no outbox pruning/retention, no UI panel
for outbox/reconciler (API, startup explicit boundary + warning only) and no background loop or automatic
reconciler: startup is an existing explicit boundary (in `console/server`) that may materialize
the idempotent catalogs and resolve open refresh rows, then warns about the rest; the person
triggers `POST /api/outbox/reconcile`, and nothing retries a task/tool/LLM/session call.

## Rules

- core keeps the policy/validation/records; this package owns only the file adapters and the
  read model; catalog/retention writes are explicit-boundary durable maintenance (catalog
  writes also driven by open outbox rows and the person-triggered reconciler), not policy,
  advice, auto-repair or automatic retry;
- durable facts are facts: no retry, replay, auto-resume, auto-enable/disable/grant,
  auto-adopt, repair or policy/advice wording (ADR 0037 Freehand check); a stale checkpoint or
  an unknown start is displayed as a fact and never acted on;
- no `@db`/SQLite imports, no core import, no process spawn, no provider-key field naming;
- the journal/checkpoint/transcript read model never mutates: every file is opened for reading
  only, nothing is created, renamed or rewritten; retention removes only old `ephemeral/`
  entries; catalog writes touch only `<home>/mcp`; the secret module only reads and returns
  bytes to the caller, never logging, storing in the DB or passing them in argv.
