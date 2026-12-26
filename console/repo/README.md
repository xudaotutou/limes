# console/repo — control-plane repositories (ADR 0037)

Domain-oriented persistence functions for the console control plane (Phase 3 of
[ADR 0037](../../docs/adr/0037-durable-and-sqlite-layers.md)). `console/server` and
`console/launcher` call these instead of `console/db` directly; `console/db` stays the SQL
adapter (schema, migrations, row types). Row mapping and transactions that belong to one
control-plane use case live here.

Modules (`records.mbt`, `repo.mbt` + `files`/`human_files`/`git`/`projects`/`audit`/`registry`/
`skills`/`tools`/`discovery`/`loaders`):

- `records.mbt` — repository/domain records (`SourceRecord`, `ArtifactRecord`,
  `HumanFileRecord`, `ProjectRecord`, `AuditEventRecord`/`AuditPageRecord`, `ProviderEntry`,
  `McpServerEntry`, `SecretRecord`, `ToolhostRecord`/`ToolhostStateRecord`, `SkillRecord`,
  `ToolRecord`/`ToolBuildRecord`/`GrantRecord`/`ControlEventRecord`, …);
- `audit.mbt` — audit append/read use cases; `audit_sink()` returns the `@core.ConsoleAuditSink`
  the server installs at composition;
- `loaders.mbt` / `registry.mbt` — provider/MCP/active-tool record loads (mapped by the server
  to core records) and person-registry CRUD;
- `files.mbt`, `human_files.mbt`, `git.mbt`, `projects.mbt` — file-fact, human-file, Git-source
  and Project rows;
- `skills.mbt`, `tools.mbt`, `discovery.mbt` — skill, tool/build/grant/control-event and MCP
  discovery persistence.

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
- no policy: validation stays in core; this layer maps rows, returns records and performs
  persistence use cases;
- return domain/repo records, not `@db.*Row` values;
- a use case that touches both SQLite and durable files is coordinated by composition/core (the
  repository does the DB half; durable-first/outbox is ADR 0037 Phase 4).
