# console/repo — control-plane repositories (ADR 0037)

Domain-oriented persistence functions for the console control plane (Phase 3 of
[ADR 0037](../../docs/adr/0037-durable-and-sqlite-layers.md)). `console/server` and
`console/launcher` call these instead of `console/db` directly; `console/db` stays the SQL
adapter (schema, migrations, row types). Row mapping and transactions that belong to one
control-plane use case live here.

Modules and the records they own:

- `files.mbt` — `SourceRecord`, `ArtifactRecord`, file-fact reads/writes and `file_facts_mode`;
- `human_files.mbt` — `HumanFileRecord` reads/insert;
- `git.mbt` — Git repository-source guards and rollback over the file-fact rows;
- `projects.mbt` — `ProjectRecord` CRUD;
- `records.mbt` — launch-record JSON accessors (append/current/find by request id); no record
  types;
- `audit.mbt` — `AuditEventRecord`, `AuditPageRecord`, audit append/read use cases and
  `audit_sink()`, which returns the `@core.ConsoleAuditSink` installed by the server at
  composition;
- `registry.mbt` — `ProviderEntry`, `McpServerEntry`, `SecretRecord`, `ToolhostRecord` and
  provider/MCP/secret/toolhost CRUD plus the reusable provider/MCP loaders;
- `skills.mbt` — `SkillRecord` and skill CRUD;
- `tools.mbt` — `ToolRecord`, `ToolBuildRecord`, `GrantRecord`, `ControlEventRecord` and
  tool/build/grant/control-event persistence;
- `discovery.mbt` — `McpDiscoveryTarget`/`McpDiscoverySave` and the guarded save of discovered
  MCP tools (re-reads the server and refuses a concurrent transport/credential change);
- `loaders.mbt` — `ToolhostStateRecord`, active-tool loaders and the narrow toolhost-state read;
- `outbox.mbt` — `OutboxEntry`/`OutboxCounts` and the ADR 0037 Phase 4a/4b outbox read/mark/count use
  cases: `list_outbox` (newest first, status filter `all`/`open`/`pending`/`failed`/`done`),
  `list_open_outbox` (open rows oldest first, reconciler order), `outbox_counts`,
  `count_open_outbox_action` (the explicit-boundary force-write check), `mark_open_outbox_done`/
  `failed` by **action** (the handler key; `target`/`fact_kind` are not part of it) and
  `mark_outbox_done`/`failed` by id, plus the action/target constants
  `refresh_mcp_catalogs`/`mcp/catalogs` and `sync_tool_active`/`tools/active`.
  There is **no enqueue API** here: rows are written by `console/db` inside the fact's own SQLite
  transaction. Only two actions are produced by the console: `refresh_mcp_catalogs` (target
  `mcp/catalogs`) and `sync_tool_active` (target `tools/active`); `activate_tool`/`revoke_tool`
  enqueue both rows in one transaction (refresh first, then sync), while the four MCP/toolhost
  mutations enqueue one refresh row; arbitrary/unknown actions exist only as manually seeded DB
  rows/tests. Enqueue is conservative for upserts/allowlist re-sets/toolhost saves even when stored
  values are unchanged (idempotent materialization; deleted-catalog repair relies on the row);
  missing deletes/rolled-back transactions enqueue nothing, a failed insert of either row rolls the
  fact and both rows back, and a failed server request can leave a pending row from an intermediate
  write (net unchanged, resolved at the next boundary).
  `last_error` is bounded at 1000 code units, may name the failed catalog/active/candidate path, and holds no
  secret/credential/value/argv;
- `repo.mbt` — package marker only.

Status: **implemented**. `console/server` and `console/launcher` production code has **0**
direct `@db` references (was 131/28); `@db`/`limes/console/db` appear only in `console/db` and
`console/repo` (server/launcher manifests keep `console/db` only in `for "wbtest"` blocks).
`scripts/check-console-layers.sh` holds the 0/0 ceilings and keeps `console/core` and
`console/durable` off both. Behavior is unchanged; tests changed only where record types
moved. `console/repo` now has its own tests — `outbox_wbtest.mbt` (3): the agreed constants and
mapping/filtering/counting of enqueued rows, marking by id affecting only listed non-done
rows (empty ids return 0), and tool activate/revoke two-row enqueue with per-action mark
isolation. The remaining repo functions are covered through
server/launcher/db tests.

Rules:

- only `console/db` imports `moonbit-community/sqlite3`; `@db` references live in `console/db`
  and `console/repo`;
- no filesystem writes, no process spawn, no network, no key/secret values;
- no task/model policy or HTTP/domain validation (those stay in core/server/launcher); only
  persistence mapping and consistency guards (for example the guarded MCP-discovery save);
- Freehand: persistence and consistency guards only — no advice, ranking, retry/replay/resume
  or auto-adopt/repair decision is made here; the repository never invents task facts. Outbox
  rows are queue facts (`pending`/`done`/`failed`, `attempts`, bounded `last_error`): marking a
  row done/failed is not retrying, and the repository never decides when to reconcile (startup is
  an existing explicit boundary in `console/server`; the person triggers `POST
  /api/outbox/reconcile`; there is no background loop or automatic reconciler). No outbox row or
  `last_error` is exposed through a model route, prompt, tool, capability or catalog; the outbox
  API is person-token only, adds no new mount, and the repository has no model-facing surface. Locally the agent gets
  `<home>` read-only at `/state`; `console.db` is `0600` there, so readability follows the existing
  uid/permissions and mount boundary (ADR 0032);
- return domain/repo records, not `@db.*Row` values;
- a use case that touches both SQLite and durable files is coordinated by composition/core (the
  repository does the DB half; `console/server` does the derived-file half). Waves 4 and 6 add the
  schema-v7 outbox for two derived projections — MCP catalogs and tool active dirs: the repository exposes only read/mark/
  count use cases and the server's explicit-boundary materialization/sync (including startup) +
  person-triggered reconciler consume them (the server advances the signature and marks rows; syncs
  the active dirs; the repository only maps and transitions facts); DB-first revoke, the
  active-dir sync, the server-side process-local `tool_active_lock` (no cross-process lock),
  DB-derived activation rollback and the candidate-manifest-name check live in server/durable, not
  here. The pre-existing toolhost start/stop-before-row
  gap, the stale-dir residual risk of a persistently failing revoke removal, last-good bytes
  served while a candidate read fails, `lstat` non-not-found treated as `Unknown`/absent
  (EACCES/EIO edge), a failed startup sync not blocking the lazy rule, candidate lstat→read
  TOCTOU, the toolhost scanning hidden/symlinked entries (pre-existing), outbox rows for other
  cross-store projections, and the rest of ADR 0037 Phase 4 (outbox pruning, UI,
  background/automatic reconciler) remain debt.
