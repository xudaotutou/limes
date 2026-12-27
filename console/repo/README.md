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
- `repo.mbt` — package marker only.

Status: **implemented**. `console/server` and `console/launcher` production code has **0**
direct `@db` references (was 131/28); `@db`/`limes/console/db` appear only in `console/db` and
`console/repo` (server/launcher manifests keep `console/db` only in `for "wbtest"` blocks).
`scripts/check-console-layers.sh` holds the 0/0 ceilings and keeps `console/core` and
`console/durable` off both. Behavior is unchanged; tests changed only where record types
moved, and there are no repo-specific tests (covered through server/launcher/db tests).

Rules:

- only `console/db` imports `moonbit-community/sqlite3`; `@db` references live in `console/db`
  and `console/repo`;
- no filesystem writes, no process spawn, no network, no key/secret values;
- no task/model policy or HTTP/domain validation (those stay in core/server/launcher); only
  persistence mapping and consistency guards (for example the guarded MCP-discovery save);
- Freehand: persistence and consistency guards only — no advice, ranking, retry/replay/resume
  or auto-adopt/repair decision is made here; the repository never invents task facts;
- return domain/repo records, not `@db.*Row` values;
- a use case that touches both SQLite and durable files is coordinated by composition/core (the
  repository does the DB half; durable-first/outbox is ADR 0037 Phase 4, not implemented).
