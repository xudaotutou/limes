# ADR 0036 — Console audit target detail and read API (schema v6)

Status: accepted
Date: 2026-12-25
Related: [ADR 0032](0032-sqlite-wal-control-plane-store.md) (SQLite store),
[ADR 0035](0035-person-console-registries-and-toolhost.md) (person registries; audit actions
remain the same 24 actions), [ADR 0033](0033-model-proposed-tool-sedimentation.md) (tools).

## Context

`console_audit` gained the person-registry actions in ADR 0035 but only recorded
`ts,user,action,session,ok`. For the session/file actions `session` identifies the target, but
the registry actions (provider/MCP/skill/secret/toolhost) write `session = ""`: the trail said
"a provider was deleted", not which one. MCP discovery also reuses `mcp_server_update`, so a
discovered tool list and a manual edit were indistinguishable. With **security and evidence**
as the next main track, the audit trail needs to identify what changed and be readable without
opening SQLite by hand.

## Decision

1. **Schema v6 adds `console_audit.detail TEXT NOT NULL DEFAULT ''`.** The append-only
   UPDATE/DELETE triggers stay; existing rows read `''`; migration v5→v6 is one `ALTER TABLE`
   inside the existing `BEGIN IMMEDIATE` migration transaction. Fresh DBs end at
   `user_version = 6`; an older console refuses a v6 DB as it would any newer schema.
2. **Detail is a small JSON object string, never a secret value.** Registry actions fill it
   (`console/server/audit.mbt` documents the shapes):
   - provider create/update/delete/default: `{"name":"<provider>"}`;
   - MCP create/delete: `{"name":"<server>"}`; manual update:
     `{"name":"<server>","source":"api"}`; discovery update:
     `{"name":"<server>","source":"discover","tools":N}` (`tools` omitted when discovery
     failed before listing); 
   - skill import: `{"skills":[...],"commit":"<40-hex>"}` (or `{"source_url":"..."}` on early
     failure); skill delete: `{"name":"<skill>"}`;
   - secret set/delete: `{"id":"<sec_...>","kind":"<kind>","label":"<label>"}` (never value);
   - toolhost start/stop/restart: `{"action":"...","mode":"...","status":"..."}`.
   Session-scoped audit rows keep their session id and empty detail. `record`/`append` take
   an optional `detail~` so existing call sites are unchanged.
3. **Read API `GET,HEAD /api/audit?limit=N&before=SEQ`** (person bearer auth, like every
   `/api/*` route): newest first; `limit` default 100, max 500 (0/negative/non-integer → 400;
   >500 clamps); `before` is an exclusive non-negative seq cursor; response
   `{"events":[{seq,ts,user,action,session,ok,detail:{...}}],"next_before":N|null}`. Empty,
   malformed or non-object stored detail is projected as `{}`. No secret values are ever
   returned.
4. **Tests and compatibility.** DB tests cover fresh v6, v5→v6 preserving rows/triggers,
   cursor/limit; core covers `detail~`; server tests cover route/Allow/HEAD, auth, ordering,
   limits, cursor, legacy rows, target details (provider/MCP/secret/skill/toolhost), discovery
   vs manual update and no secret values. The legacy JSONL importer and the golden contract
   keep their existing columns/transcripts; `detail` is additive and not snapshotted by the
   golden reader.

## Consequences

- An audit row now names the provider/MCP/skill/secret/toolhost it acted on; discovery and
  manual MCP edits are distinguishable; the trail is readable over the authenticated API.
- Operators must not put credentials in detail; the code only writes ids/names/labels.
- Schema v6 is a breaking DB version in the safe direction (older consoles refuse it); keep a
  pre-upgrade backup as documented in ADR 0032.
- There is no dedicated Audit view in the browser UI yet; `GET /api/audit` (and SQLite) is the
  read entry. A read-only Audit view and per-action filters are follow-up UI work.

## Update 2026-12-25 — `skill_update` (25th action) and richer detail/failure coverage

The schema, read API and "never a secret value" rule above are unchanged. Later on the same
day the audit coverage was extended without a schema change:

- A 25th action, **`skill_update`**, records `{"name":"<skill>","enabled":true|false}` for
  `PUT /api/skills/{name}`. The "24 actions" wording above is historical; current counts and
  lists are in [console/README.md](../../console/README.md), [docs/operations.md](../operations.md)
  and the source (`console/core/audit.mbt`).
- `POST /api/providers/{name}/default` records `provider_update` with
  `{"name":"<provider>","source":"default"}`; a manual `PUT` keeps `{"name":"<provider>"}`.
- A session-scoped provider override keeps the session id as its target and records
  `{"provider":"<name>"|null}` in `detail` (previously empty).
- Failure paths now audited false: unknown-server/DB-read failures of MCP discovery
  (`mcp_server_update`, `{"name","source":"discover"}`), inline credential allocation/store
  failures (`secret_set` plus the owner `provider_*`/`mcp_server_*` action), and unknown or
  invalid secret ids on `DELETE /api/secrets/{id}` (`secret_delete`, `{"id":...}`). Remaining
  gaps (some post-mutation re-reads and the unlink-failure nuance) are listed in
  [docs/limitations.md](../limitations.md).
