# MCP — external tools through the credential gateway

**On this page:** [Catalog](#the-catalog) · [Derived projections: outbox and reconciler](#derived-projections-outbox-and-reconciler-adr-0037-phase-4a4b) · [`limes-mcp`](#limes-mcp) · [Tool loop](#the-tool-loop-closed) · [Model-proposed tools](#model-proposed-tools-adr-0033-phase-1) · [Artifact metadata](#artifact-metadata-and-get-apitools) · [Gateway route](#the-gateway-route) · [Phase 2 missing](#phase-2-what-is-deliberately-missing) · [Console credentials](#console-owned-registries-and-credentials-adr-0035)

Status: console-managed (ADR 0035, v0.21.0). The console owns the MCP server registry (`mcp_servers`/`mcp_server_sessions` in `console.db` schema v7; the v7 outbox backs two derived projections — MCP catalogs and tool active directories — below) and the per-server credentials (values in the console secret store, referenced by `credential_ref`; never in the DB); the person manages them in the **MCP** view or `/api/mcp-servers`, including a **person-triggered** `tools/list` discovery (`POST /api/mcp-servers/{name}/discover`). A per-session gateway verifies a session capability token, leases a credential from the console and proxies standard MCP JSON-RPC. The Phase 1 env-key relay remains only for console-less Compose/manual gateway deployments. Model-proposed tools ([ADR 0033](adr/0033-model-proposed-tool-sedimentation.md), Phase 1) add a synthesized `limes_control` server and DB-backed active tools to the same catalog/lease path; the toolhost stays DB-free and is managed locally by the console from the dedicated image. Automatic/background discovery, OAuth refresh-token custody, resources/prompts and true streaming are pending.

The host does **not** speak MCP; the model reaches external tools as it reaches a compiler: with a command. The client library is reusable. A typed host tool import is **not planned**: the constrained `limes-mcp` bridge is the chosen call path and the five-import contract stays final ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md); [ADR 0014](adr/0014-tools-capability.md) is rejected).

The design goal is ADR 0003's, applied to a second credential class: an MCP server needs a token; in the sandbox environment a model command could read it. So the token lives in the gateway — which injects leased provider/MCP credentials and never runs a command — and the sandbox gets a client that knows only a name:

```
agent container (uid 1000, no key)                gateway container (--network=container:agent)
  bash -lc "limes-mcp call github search_code ..."
       |
       | POST 127.0.0.1:18990/mcp/github/search_code      (no credential)
       | body {"jsonrpc":"2.0",...,"params":{"name","arguments"}}
       v
  limes-llm-gateway  --- leases server URL + credential from the console (or uses
       |                   LIMES_MCP_GITHUB_URL / _KEY(_FILE) in a console-less run)
       |              --- wraps/validates one JSON-RPC tools/call
       |              --- adds Authorization: Bearer <key>
       |              --- appends one ledger line (model = mcp:github/search_code)
       v
  https://api.githubcopilot.com/mcp/        (upstream MCP server, Streamable HTTP / JSON)
```

Two surfaces exist:

| surface | who reads it | where |
|---|---|---|
| the catalog | the model (`cat`/`limes-mcp list`) | per-session `/state/mcp/catalogs/<session>.json` or the global `/mcp/catalog.json` (read-only, `$LIMES_MCP_CATALOG`); derived from `console.db` (or a hand-written file in a console-less run) |
| the registry | the console/person | `console.db` → `mcp_servers`, `mcp_server_sessions` (managed in the **MCP** view / `/api/mcp-servers`) |
| the credentials | the console secret store, leased to the gateway | `<secrets_dir>/<sec_…>` on the console; the gateway receives a lease per call. Console-less Compose/manual gateway runs use `LIMES_MCP_<SERVER>_*` env |

## The catalog

One JSON file per consumer, mounted read-only and named by `$LIMES_MCP_CATALOG` (default
`/mcp/catalog.json`). In a console-managed deployment it is a **derived file**: the console
writes it from `console.db` (the `<home>/mcp` file I/O is `console/durable/mcp_catalog.mbt`
behind core's `McpCatalogSink` port, installed by `console/server`; see [the catalog](#the-catalog) and [Serving, catalogs, environment and gateway](#serving-catalogs-environment-and-gateway));
a hand-written file remains supported for console-less Compose/manual runs:

```json
{
  "servers": [
    {
      "name": "github",
      "url": "https://api.githubcopilot.com/mcp/",
      "tools": [
        {"name": "search_code", "description": "Search code across repositories"},
        {"name": "get_file_contents", "description": "Read one file"}
      ]
    }
  ]
}
```

- `name` is the key for everything else: the lease/policy keys and the ledger derive from it. In a console-less run the gateway's env variables derive from it: `LIMES_MCP_` + name uppercased, every non-alphanumeric folded to `_` (`my-server.v2` → `LIMES_MCP_MY_SERVER_V2_URL`).
- `url` is informational for the model; the gateway forwards to the URL the console leases (or its own env in a console-less run). In a console-managed run the DB `mcp_servers` row is the one source; the catalog is regenerated from it.
- `tools` is discovery data: names, descriptions and `inputSchema` when supplied (the console catalog includes what the person stored; a hand-written one may omit it). A console-managed server may store `tools: []` until the person supplies its list (by hand or via **Discover tools**, below). The gateway's per-session policy is authoritative.
- A missing or unreadable catalog is not fatal: `limes-mcp` exits non-zero naming the variable to fix; a run that never uses tools is unchanged.
- `deploy/mcp/catalog.json` ships as `{"servers": []}` — "no external tools", the safe default for the console-less Compose path.

**Discover tools (person-triggered `tools/list`).** `POST /api/mcp-servers/{name}/discover` (the **MCP** card's **Discover tools** button) probes one saved server and saves its live tool list: the console reads the server's stored URL, auth header and secret (the value-file read is `console/durable/secrets.mbt` behind core's `SecretReadPort` port), sends `initialize` (offering 2025-06-18 / 2025-03-26 / 2024-11-05, then carrying the negotiated `MCP-Protocol-Version`), `notifications/initialized`, and `tools/list` with the same auth header. It accepts JSON or SSE (`text/event-stream`) responses, carries an `Mcp-Session-Id` returned by `initialize`, and follows `nextCursor` pages. Discovered entries are validated by the same `mcp_tools_from_json` rules as a manual list (`name`, optional `description`/`inputSchema`; duplicates and invalid names refused) and saved to `tools_json`; the response is `200 {server, discovered}`, catalogs are refreshed and the audit row is `mcp_server_update` (ok true), because the stored tool list changed. Failures leave the row untouched and audit `mcp_server_update` false: unknown server `404`, a concurrent URL/auth/credential change `409`, an `auth_header` with no credential `400` before any request (a blank auth header is a public server; a stored credential is then ignored, as in the lease), upstream HTTP/JSON-RPC/transport/protocol failures `502`, a credential-read/DB-read or save failure `500`. Bounds: 10 s per request, 4 MiB per response, 20 pages, 256 tools. Adding/editing a server still makes **no** network probe, and nothing discovers in the background. The credential is read only for this probe and the lease; it is never returned, logged or written.

**Per-session catalogs and the merged control.** Before launch the console writes `<home>/mcp/catalogs/<session>.json` and points `LIMES_MCP_CATALOG` at it; `<home>/mcp/catalog.json` stays the global default. Effective control merges the DB `mcp_servers` rows (`mcp_server_sessions` allowlists; `enabled` flag), active DB tools (server `limes_tool_<name>` at the managed toolhost URL or an external `LIMES_TOOLHOST_URL`, governed by `session`/`shared` scope), and synthesized `limes_control` (proposals on + console self URL). Person-created MCP servers may not be named `limes_control` or start with `limes_tool_*` (API validation refuses them). Catalogs are discovery data; the gateway's lease/policy is authoritative. Core owns the catalog shape, enable rule, session-id validation and rewrite set; the `<home>/mcp` file I/O and raw candidate listing are `console/durable/mcp_catalog.mbt` (`mcp_catalog_sink()` mapped onto core's `McpCatalogSink` by `console/server`), and the security gate allows catalog writes only there. See [Model-proposed tools](#model-proposed-tools-adr-0033-phase-1).

Catalogs are materialized at explicit boundaries whenever effective control changes (MCP server create/update/delete, allowlist update, tool activation/grant/reject/revoke, toolhost save, startup where practical) **or** an open `refresh_mcp_catalogs` outbox row exists, and on demand from `/internal/mcp/lease` or `/internal/mcp/policy`; a session's file appears before its container launches with only its allowed servers/tools. When the effective control is unchanged and no outbox row is open, a read-side refresh does no file I/O. Since 2026-12-27's wave 4 the derived catalog store is outbox-backed, and since wave 6 the derived tool active directories (`<home>/tools/active/`) are the second outbox-backed projection — see [Derived projections: outbox and reconciler](#derived-projections-outbox-and-reconciler-adr-0037-phase-4a4b).

## Derived projections: outbox and reconciler (ADR 0037 Phase 4a/4b)

Two derived projections are tracked by outbox rows in [schema v7](../console/README.md#control-plane-store-consoledb): the derived MCP catalogs (`<home>/mcp/catalog.json`, `<home>/mcp/catalogs/<session>.json`; `refresh_mcp_catalogs`, wave 4) and the derived tool active directories (`<home>/tools/active/`; `sync_tool_active`, wave 6) ([ADR 0037](adr/0037-durable-and-sqlite-layers.md#update--2026-12-28-wave-6-phase-4b--tool-active-directory-outbox-projection-db-first-revoke-startup-sync)). This is **Phase 4a/4b**, not the whole phase: only these two projections use outbox rows; other cross-store writes (file seeds/uploads/workspaces/snapshot blobs, human files, Git seeds, skills bytes/enable state), pruning, a UI and a background/automatic reconciler remain debt (see [limitations](limitations.md#control-plane-store-and-platform-limits)). The facts API shape is unchanged; an older wave-5 v7 console treats `sync_tool_active` as an unknown action failed fact and does not maintain active dirs (no data loss; keep the pre-upgrade backup).

The outbox is a durable to-do list for host-owned derived files/repositories: `console.db` is the durable fact store, the DB's active tool rows decide the desired active set, candidates are authority for artifact bytes, and the active directories are a derived, non-authoritative projection synced at explicit boundaries.

- **Same-transaction enqueue; two actions.** Two actions are produced by the console: `refresh_mcp_catalogs` (`target="mcp/catalogs"`) and `sync_tool_active` (`target="tools/active"`; exported constants `outbox_action_sync_tool_active`/`outbox_target_tool_active` in `console/db` and `console/repo`). Four mutations — `upsert_mcp_server`, `delete_mcp_server` only when a row was actually deleted, `set_mcp_server_allowlist`, `save_toolhost` — enqueue one `refresh_mcp_catalogs` row inside the same SQLite transaction as the fact. `activate_tool` and `revoke_tool` enqueue **two rows each in one transaction**: `refresh_mcp_catalogs` first (lower id), then `sync_tool_active`, same `created_at` and reason (`activate_tool`/`revoke_tool`), fact kind `tool`, fact id = tool id. Upserts, allowlist re-sets and toolhost saves enqueue **conservatively** even when the stored values are unchanged (materialization is idempotent, and deleted-catalog repair relies on the row); a missing delete or a rolled-back DB transaction enqueues nothing; a failed insert of either row rolls the tool/grant/revocation and both rows back. Server-level compensation around a failed request can leave a pending refresh row from an intermediate write when the net stored state is unchanged; that row is harmless and idempotent. Only these two actions are produced; arbitrary/unknown action rows exist only as manually seeded DB rows/tests. Each row carries the fact kind/id, the action/target, a fixed `{"reason":"<mutation>"}` detail object and no secret, credential, value, argv or user content. There is no public enqueue API; enqueue is private to `console/db`, and `console/repo` exposes read/mark/count use cases only.
- **Row facts.** `status` is `pending` (enqueued, not yet attempted), `done` or `failed` (last attempt failed); `open` = pending + failed. Every done/failed mark increments `attempts`; `done` clears `last_error`; `failed` stores a bounded (≤1000 **code units**) factual error — it may name the failed catalog, active-directory or candidate path, never a secret/credential/value/argv. Rows are **never deleted/pruned** yet (no outbox retention).
- **Explicit boundaries — MCP catalogs.** `refresh_mcp_registry` materializes when the effective control signature changed **or** an open `refresh_mcp_catalogs` row exists (`count_open_outbox_action`), so an enqueued row always forces an actual idempotent write — repairing a deleted or stale catalog even when the signature is unchanged. Only after a successful materialization does `state.mcp_signature` advance and do open action rows become `done`; a failed write warns and marks open action rows `failed` with the factual error. The global and per-session catalog writes are both attempted and their errors joined, so a partial failure can leave one new catalog file: catalogs are non-authoritative, the signature stays old, the rows stay failed, and the next explicit boundary or person-triggered reconcile repairs them (no atomic rollback across catalog files is claimed). A failed open-row count conservatively materializes instead of marking rows done without a write; DB mark failures are warnings only. With unchanged signature and zero open rows there is no file I/O and no marking.
- **Explicit boundaries — tool active directories (wave 6).** `sync_tool_active_dirs` loads the DB active tools through `@repo.list_active_tools` and calls `@durable.sync_active_tools(home, specs)`: a full idempotent sync of `<home>/tools/active/` that validates names and duplicate name/id up front (tool-id format is checked when the candidate is read; duplicate name/id refused before any FS change), removes every entry not in the desired set first (revoked/stale/orphan files and hidden `.tmp-*`/`.old-*` staging; symlinks unlinked, never followed), then materializes each desired tool from its candidate via the existing atomic `0755`/`0644` materializer, **requiring the candidate manifest `name` to equal the desired active tool name** (a mismatch is a per-tool error — `candidate manifest names tool "x", not the desired active tool name "y"` — leaving the last-good dir and letting other tools proceed); per-tool candidate/read/materialize failures are joined (`could not materialize active tool "name": ...`), other tools proceed, and an existing last-good active directory for a failed tool is preserved. Empty specs create no `tools/`/`active` when absent (or empty an existing active root); symlinked/non-directory roots are refused; no DB/toolhost/policy/candidate deletion. `refresh_tool_active_dirs` then marks all open `sync_tool_active` rows done (or warns and marks them failed with the factual error); marking failures are warnings only. Person grant reads the candidate through `@durable.read_tool_candidate_artifact` (id pattern `tl_`+24 hex; lstat chain no symlinks; manifest regular ≤ cap, valid UTF-8, parsed; entry regular non-empty ≤ cap; wasm SHA-256 must match the manifest; writes nothing; the server's former direct candidate reader is removed), pre-materializes before the DB activation (candidate/materialize failure → `500`, DB pending unchanged; **DB failure rolls the pre-materialized dir back through a DB-derived active-dir refresh, not a blind remove-by-name** — the pending tool's pre-materialized orphan is removed while every other active tool's directory is preserved/rebuilt — and returns `500`), then after the committed DB activation runs `refresh_tool_active_dirs` (sync failure warns and leaves a failed fact, never a `500`) before ensuring the toolhost, recording events and refreshing catalogs. Auto-activation (`propose_and_activate`) has the same pre-materialize/rollback behavior and the same post-commit sync. **Revoke is DB-first:** `repo.revoke_tool` commits (tool and grant revoked + both outbox rows), then `refresh_tool_active_dirs` removes the active directory and repairs stale/orphans; a DB failure (e.g. not active) leaves the active dir untouched and returns `500`; a committed revoke whose sync fails warns, keeps the DB fact revoked, still removes the tool from the catalog when its refresh succeeds, leaves the `sync_tool_active` row failed and the sync failure never becomes a `500` (a later control-event/DB-read failure can still be `500`) — the next startup boundary or the person-triggered reconcile retries it, and a persistently failing removal also makes startup sync fail and can leave a toolhost started over the stale dir. The old pre-DB `remove_active_tool` is gone. **Residual risk:** if active-dir removal keeps failing, a stale revoked directory can remain on disk and a hot-reloading toolhost may still serve it until a boundary/reconcile succeeds (the catalog no longer advertises it, `GET /api/outbox` shows the failed fact, and a person can retry); the "remove active dir before DB revoke" rollback gap is replaced by DB-first + visible repair, not by an atomic filesystem transaction.
- **Concurrency serialization (wave-6 P1 fix).** A package-level, **process-local** `@async.Mutex` `tool_active_lock` in `console/server/mcp_registry.mbt` serializes the DB active-tool commit, candidate read/pre-materialize, active-dir sync and `sync_tool_active` marks across person grant, auto `propose_and_activate`, revoke, the reconciler's `sync_tool_active` group and the startup refresh. The lock is acquired **before** the pending/live status check and held through the commit and sync (released via `defer` on every return/cancellation path); a concurrent second grant therefore observes the committed state — one `200`, one `409` (`is not pending`), one grant/activation event pair, one active dir and no open/failed row from the loser — and a stale DB active-tool snapshot can no longer re-materialize a revoked tool or mark newer rows done. A failed activation rollback is a DB-derived refresh (above), not a blind `remove_active_tool`. **Scope:** process-local only, one console process per home; there is no cross-process lock, so two console replicas against the same home remain unsupported (one replica, ADR 0032). **Residuals accepted:** last-good active bytes for a DB-active tool can still be served by a hot-reloading toolhost while its candidate read fails until repair; `lstat` errors other than not-found are treated as `Unknown`/absent (host-FS EACCES/EIO edge; a sync could mark done with inaccessible remnants); a failed startup sync does not block the existing lazy toolhost start (stale dirs may keep/start it); candidate read is lstat-then-read (a host-tamper TOCTOU window, not an attacker-writable path); the toolhost scans hidden/symlinked entries (pre-existing); no background loop or cross-process lock.
- **API (person token only).** `GET,HEAD /api/outbox` returns newest-first facts with the same response shape: `status` default `open` (`open|pending|failed|done|all`), `limit` default 50/max 200 (400 invalid), body `{summary:{pending,failed,done}, status, limit, rows:[{id,created_at,fact_kind,fact_id,action,target,attempts,status,last_error,detail}]}`; `summary` always covers every status and `detail` is parsed tolerantly (empty/malformed → `{}`). `POST /api/outbox/reconcile` is the **strictly person-triggered** reconciler: it lists open rows oldest-first (`id ASC`), groups by **action** (the handler key; `target`/`fact_kind` are not part of it), runs each group's handler at most once per batch in first-appearance action order (rows within a group are id order) — `refresh_mcp_catalogs` loads the effective control and materializes the catalogs; `sync_tool_active` loads the DB active tools and syncs the derived active directories under the shared `tool_active_lock` (no DB fact/grant/toolhost/session writes — only that group's outbox marks — no toolhost start/stop, no audit, no journal/checkpoint) — marks **only that group's ids** done/failed, marks unknown actions failed with the factual `no reconciler handler for outbox action "<action>"`, processes up to `limit` (default 20/max 100), and returns `200` facts `{processed, done, failed, summary, results:[{id,action,fact_kind,fact_id,status,last_error}]}` even when rows failed. Only **outbox-table** read/mark (and summary/outbox-list) errors are `500` — an effective-control/registry load failure, active-tool load/sync failure, catalog write failure or unknown action is recorded as a failed fact with `200`. It is idempotent for the produced actions (a clean second pass returns `processed:0`); unknown action rows are marked failed and remain failed (later reconcile passes retry them), and there is no head-of-line guarantee for manually seeded unknown action rows. Both routes use the existing person bearer auth, exact-path routing, `405` with `Allow`, and auth-before-404/405; no request body is required for reconcile (any body is ignored). Neither route is a model route and neither records an audit row (the 25 actions are unchanged).
- **Startup explicit boundary; no background retry.** There is no background loop, no automatic reconciler and no UI panel (API, startup explicit boundary + warning only). `initialize_registries` runs the tool active-directory explicit boundary **first** (`refresh_tool_active_dirs`, self-locking `tool_active_lock`): it repairs missing/stale active dirs for DB-active tools and removes orphans/hidden entries **before** the existing lazy-start/refresh check, resolves open `sync_tool_active` rows (a failed sync marks them failed; a later startup with the blocker gone syncs and marks them done), warns on failure marks, and never starts/stops a toolhost or calls the reconcile API. The existing managed-toolhost lazy-start/refresh block then runs on the now-synced directory: if active dirs remain nonempty on the socket backend, the existing lazy rule may start the managed toolhost (sync itself does not; external override/Noop unaffected); **a failed startup sync does not block this lazy rule**, so stale or inaccessible dirs may still keep/start the toolhost. The startup sync failure is a failed fact + warning (not a startup failure). Provider reload follows (`reload_provider_control`), then `refresh_mcp_registry` — the other explicit boundary: a new process starts with no signature, so startup materializes the derived catalogs (idempotent host-owned writes) and, on success, resolves open `refresh_mcp_catalogs` rows (a failed write marks them failed; a later startup with the blocker gone materializes and marks them done, as the restart test pins) — and finally `report_outbox_startup`. That report prints a warning when pending+failed > 0 (e.g. the blocker persists, or an unknown action remains): `N derived-projection outbox row(s) need reconciliation (pending P, failed F); POST /api/outbox/reconcile retries host-owned projection writes (MCP catalogs, tool active dirs)`. The startup explicit boundaries may already have resolved rows before this warning reads the summary. It never calls `POST /api/outbox/reconcile`, and never retries a task, tool call, LLM request or session. The person-triggered reconcile and the next explicit boundary retry failed rows. A fresh console home records one `toolhost` outbox row at startup (`save_toolhost`), which startup refresh materializes and marks done — the baseline is one `done` row, and fresh home creates no `tools/`/`tools/active` directories. Runbook: [operations](operations.md#console-state-store-sqlite-wal).
- **Freehand check.** *What stays with the model/person:* the model decides the task and calls tools; the person inspects row facts and triggers reconciliation; the gateway lease/policy remains authoritative for what any session may call. *What the environment enforces:* host-owned storage maintenance only — DB active tool rows decide the desired active set; candidates are authority for artifact bytes; active directories are derived/non-authoritative and now outbox-backed (`sync_tool_active`); the reconciler writes the derived MCP catalogs and syncs the derived tool active directories (idempotent projections, never authority) and never changes DB facts (MCP servers, allowlists, tools, grants, toolhost rows, secrets), enablement, policy, sessions or launches, never starts/stops a toolhost, never reads the host journal/checkpoint, and never retries a task, tool call, LLM request or session. Revoke is DB-first; a committed revoke whose sync fails keeps the revoked fact and a failed `sync_tool_active` row (repaired at the next startup boundary or the person-triggered reconcile), with the residual stale-dir risk noted above. Active-dir mutations/syncs serialize on the process-local `tool_active_lock` (one console process per home; no cross-process lock); last-good active bytes can still be served by a hot-reloading toolhost while a candidate read fails, `lstat` errors other than not-found are treated as `Unknown`/absent (EACCES/EIO edge), a failed startup sync does not block the lazy rule, candidate read is lstat-then-read (host-tamper TOCTOU), and the toolhost scans hidden/symlinked entries (pre-existing). There is no background loop, automatic reconciler or UI panel; startup may run the explicit-boundary active-dir sync and catalog refresh and resolve open rows, and the existing lazy rule may then start the managed toolhost when active dirs remain nonempty. *Facts vs policy:* `pending`/`failed`/`done`, `attempts`, `served` and bounded `last_error` are facts; no advice, ranking, auto-resolution or retry classification is emitted, and the startup warning is factual, not a recommendation. `last_error` is bounded factual text (≤1000 code units) with no secret/credential/value/argv; it may name the failed catalog, active-directory or candidate path and is visible only through the person-token API and the console log. *What the model can see:* no outbox row or `last_error` is exposed through a model route, prompt, tool, capability or catalog; the outbox API is person-token only and adds no new mount. Locally the agent gets `<home>` read-only at `/state`; `console.db` is `0600` on that bind, so its readability follows the existing uid/permissions and mount boundary (ADR 0032), not an outbox-specific gate. The model cannot write the tool store or edit grants/rows and gets no new route, prompt, tool or capability; missing/invalid candidates are facts (a failed `sync_tool_active` fact), last-good active dirs are preserved and never authority. Secret values never appear in outbox rows, the API or catalogs.

## `limes-mcp`

A small static Rust binary (`crates/mcp/`, `just mcp-musl`) that runs **inside the sandbox**. It
holds no credential and has no network route except loopback.

```sh
limes-mcp list              # servers and tools, human readable
limes-mcp list --json       # the catalog document, machine readable
limes-mcp call github search_code '{"query": "fn main"}'
limes-mcp call public ping  # arguments default to {}
limes-mcp call limes_tools hello_tool '{}' --idempotency-key call-1
limes-mcp call limes_control tool.propose '{"manifest_path":"dist/tool.manifest.json"}'
```

- It first checks the catalog: an unknown server/tool is a local error listing what exists, before any HTTP.
- Then it POSTs to `http://127.0.0.1:$LIMES_GATEWAY_PORT/mcp/<server>/<tool>` (default 18990; if unset, the host:port of `$LIMES_API_BASE`). No `Authorization` header — there is nothing to send.
- `--idempotency-key <key>` adds `params.idempotency_key` to the JSON-RPC `tools/call`; the gateway preserves it when rebuilding the upstream envelope; the Limes toolhost stores started/succeeded/failed/unknown and never auto-retries an unknown outcome. Other MCP servers may ignore it.
- The response body is printed byte for byte. A JSON-RPC `error` object is reported as an error (non-zero exit), not as tool output.
- A failed/slow call is a clear sentence: the gateway's own error, "cannot reach the MCP gateway ... (is the credential gateway running?)", or "timed out ... raise LIMES_MCP_TIMEOUT_MS".

Environment it understands:

| variable | default | meaning |
|---|---|---|
| `LIMES_MCP_CATALOG` | `/mcp/catalog.json` | catalog path |
| `LIMES_GATEWAY_PORT` | `18990` | gateway port on 127.0.0.1 |
| `LIMES_API_BASE` | — | used for host:port when `LIMES_GATEWAY_PORT` is unset |
| `LIMES_MCP_TIMEOUT_MS` | `60000` | per-call timeout |

If `LIMES_MCP_<SERVER>_KEY`/`_KEY_FILE` is visible in the client's own environment, it prints a warning (variable **name** only, never the value): a deployment bug the gateway design exists to prevent.

## Local Wasm tools (`limes-toolhost`)

A local artifact server is optional and sits behind the same gateway. It has two serving
modes:

- **Manual mode:** `limes-toolhost serve <manifest...> --listen 127.0.0.1:PORT` serves the named artifacts at `/mcp`; add that URL as one MCP server in the **MCP** view / `POST /api/mcp-servers` (with its `tools` list and optional `artifact` metadata). The server's `sessions` allowlist is the per-session allowlist. This is the manual/external path for hand-run artifacts and external MCP servers.
- **Directory mode (model-proposed tools):** `limes-toolhost serve --tools-dir <DIR> --listen 127.0.0.1:PORT` serves the console-materialized active set, one tool per `/mcp/<name>`, hot-reloading as the directory changes; see [Model-proposed tools](#model-proposed-tools-adr-0033-phase-1). Locally the console manages this container itself (`--tools-dir /tools`, active dir read-only). Exactly one of manifest arguments or `--tools-dir` is required; both is a usage error.

In both modes the manifest permissions become a deny-by-default moonrun policy inside the toolhost; the gateway still owns credentials, and the toolhost holds none, no compiler and no DB.

The toolhost accepts optional MCP field `params.idempotency_key`: `succeeded`/`failed` replays the stored result; `started` returns an unknown outcome and is never auto-retried. `LIMES_TOOLHOST_STATE` names a persistent file when the record must survive a restart; `LIMES_TOOLHOST_STATE_DIR` instead uses `<dir>/idempotency.json`. The **console-managed local container** sets `LIMES_TOOLHOST_STATE=/state/idempotency.json` and mounts `<home>/tools/state` read-write at `/state`, so started/finished/unknown facts survive container recreate (back up `tools/state/` with `tools/`); it still records facts only and never auto-retries an unknown outcome. A hand-run or external toolhost sets its own state env/volume; without one, records last only for that process/container lifetime.

The toolhost has no compiler or provider/MCP key. It verifies `wasmSha256`, caps output at 1 MiB, kills a runaway process group, and accepts `Content-Length` and chunked bodies. The manifest format is `schemas/tool-manifest.v1.json`; `limes-forge` applies the schema, the verifier keeps its own parser, and both assert `tests/fixtures/schemas/tool-manifest/` ([schemas/README.md](../schemas/README.md)). Path `limes-mcp -> gateway -> toolhost` adds no WIT import; `work.execute` stays the model's only entry primitive.

**The builder image is `limes:code-moonbit`** (`just image-code-moonbit`): `/usr/local/bin/limes-forge` (static), `/usr/local/bin/limes-toolhost` (static) and the MoonBit toolchain (`moon`, `moonrun`) — where a shell-enabled session builds/tests a tool. No provider/MCP key or session data. The `forge` grant (`LIMES_ALLOW_FORGE`, console `allow_forge`) is best-effort: the host refuses a command whose first token is `limes-forge` when off (`0`/`false`/`no`/`off`; unset allows bare CLI/legacy sessions), with the shell-grant shape. A grant statement, not a security boundary; the image is the gate (`forge` defaults off in `schemas/session-capabilities.v1.json`).

**The toolhost image is `ghcr.io/xudaotutou/limes-toolhost`** (local dev tag `limes-toolhost:dev`, built with `just image-toolhost`; `Containerfile.toolhost`): static-musl `limes-toolhost` + runtime-only `moonrun` on Debian slim, user `1000:1000`, no compiler or key. The local console's socket launcher runs it as the managed `limes-toolhost` container on `limes-console-net` (`<host_home>/tools/active:/tools:ro`, `<host_home>/tools/state:/state` rw, `LIMES_TOOLHOST_STATE=/state/idempotency.json`, `serve --tools-dir /tools --listen 0.0.0.0:19876`, no host port, console-owned labels, running as the launcher user) and reports status/start/stop/restart at `/api/toolhost`; `LIMES_TOOLHOST_IMAGE` overrides the image. A host process binds `127.0.0.1:<port>`; a container on a private Compose/session network binds `0.0.0.0:<port>` inside it and must be reachable only from the gateway (its `serve` executes artifacts — never expose it publicly).

**Adding a local Wasm artifact** is a person action in the **MCP** view or `POST /api/mcp-servers` (server `{name, url, tools[], artifact?, credential?|credential_ref?, sessions?}`); the `artifact` object carries the manifest identity + `visibility`. `limes-toolhost register --print <manifest...> --url <url>` remains a manifest-verifying helper that prints a server entry to transcribe; its `--registry` file is no longer read by the console.

**Hot reload.** There is no registry file to re-read. The console materializes catalogs from `console.db` on the next MCP-touching request — startup, `POST /internal/mcp/lease` or `POST /internal/mcp/policy`, `POST /api/sessions` (before launch), `POST /api/mcp-servers/{name}/discover` — and after every MCP server, allowlist, DB-tool or toolhost change (which enqueues an outbox row, so the write is forced), so new entries appear without restart. `GET /api/tools`/`HEAD` is read-side and only writes when the signature changed or an open row exists. The DB control is always loaded and reports enabled even with zero servers, so a change rewrites `<home>/mcp/catalog.json` and the per-session catalogs; deleting or disabling the last server clears stale entries (the catalogs then contain only `limes_control` if it is offered, or an empty server list). The managed toolhost is started and reported by the console; an external toolhost is the person's responsibility.

To build and add a tool manually, follow [the create-tool skill](../skills/create-tool/SKILL.md).

**Directory mode: `--tools-dir`.** Layout: `<DIR>/<tool>/tool.manifest.json` + the entry `.wasm`. The entry resolves relative to the manifest directory (forge writes plain `tool.wasm`; the console validator restricts `entry` to a plain `.wasm` filename). The toolhost scans on **each request** so additions/removals/replacements are hot; it verifies each manifest and Wasm digest and skips invalid/duplicate entries with a stderr warning. No DB, compiler or key. Routing:

- `POST /mcp/<name>` serves only the artifact named `<name>`: `tools/list` returns that one tool; a `tools/call` with a different `params.name` is JSON-RPC error `-32602`.
- `POST /mcp` serves all currently valid tools (debug/compat); the per-tool URLs are what the catalog uses.
- An unknown `/mcp/<name>` is **HTTP 404**; existing idempotency, timeout and output-cap behaviour is unchanged.

The console starts this service once (managed local container) and syncs `<home>/tools/active/<name>/` from the DB active tool set at explicit boundaries (activation, revoke, startup, person-triggered reconcile) while rewriting catalogs, so no per-tool restart or registry edit is needed; the toolhost scans on each request, so a hot reload can observe an active dir mid-sync. The toolhost still never reads or writes `console.db`.

## The tool loop, closed

A model notices a repeated task is expensive or error-prone as ad-hoc shell, writes a tool artifact, builds/tests it, and later sessions call it as a tool. It is **closed** as of 2026-12-20 ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md), roadmap item 1). Phase 1 model-proposed sedimentation ([ADR 0033](adr/0033-model-proposed-tool-sedimentation.md)) adds a second path: the model proposes its artifact and the person grants capabilities. Person-configured MCP servers and manual artifacts cover external/manual tools.

| step | who | how |
|---|---|---|
| author + build | model in a shell-enabled, `allow_forge` session | `limes:code-moonbit` carries `limes-forge`, `limes-toolhost`, `moon`, `moonrun`; model writes `tool.json` + `src/` and runs `limes-forge build`. `LIMES_ALLOW_FORGE=0` refuses a direct `limes-forge` command (best-effort grant; image is the gate) |
| test | same session | `limes-forge test` → `limes-toolhost run` |
| propose (model path) | model | `limes-mcp call limes_control tool.propose '{"manifest_path":"dist/tool.manifest.json"}'`; console validates and copies to `<home>/tools/candidates/`. Empty-permission pure-compute tools auto-activate; `fs`/`net`/`env`/`process` requests stay pending |
| grant / reject / revoke | person | `GET /api/tool-proposals` and `POST /api/tool-proposals/{id}/grant|reject|revoke`; grant body `{scope?:"session"|"shared"}` (default `session`). Capability/safety decision, not a judgment on whether the abstraction is worth keeping |
| serve (model path, local) | console | the console manages the `limes-toolhost` container (`serve --tools-dir /tools`, active dir read-only at `/tools`, state dir read-write at `/state` with `LIMES_TOOLHOST_STATE`); each active tool is at `/mcp/<name>` and hot-reloads as the console adds/removes tools; status/start/stop/restart in the **Toolhost** view or `/api/toolhost`; `LIMES_TOOLHOST_URL` is an external override only |
| serve + server entry (manual/external path) | person | `limes-toolhost serve <manifest...> --listen …` (or an external MCP server), then add it in the **MCP** view / `POST /api/mcp-servers` with its `tools[]` and optional `artifact`; the console rewrites catalogs from `console.db` |
| discover + call | model | `limes-mcp list`/`describe`/`call`; catalog at `$LIMES_MCP_CATALOG`; DB tools appear as `limes_tool_<name>` while the managed toolhost runs (or `LIMES_TOOLHOST_URL` is set), `limes_control` with proposals on + console self URL |
| containerized local console | person | `start` (Linux) / `limes-launcher up` (Windows/Kiri) forwards `LIMES_PERSON_LABEL`, `LIMES_TOOLHOST_IMAGE`, `LIMES_TOOLHOST_URL`, `LIMES_TOOL_AUTO_GLOBAL`, `LIMES_TOOL_PROPOSALS`; registries/secrets/skills are console-managed; the managed toolhost runs on `limes-console-net` with `<home>/tools/active` read-only and `<home>/tools/state` read-write at `/state` (`LIMES_TOOLHOST_STATE`) — see [local-first](local-first.md#tools-wasm-tool-artifacts) |

`tests/tool_loop_tests.sh` (in `just check`) walks the scenario offline: build/test, a person-created MCP server via `POST /api/mcp-servers` + a write-only secret, model-proposed pure-compute auto-activation → catalog → call, pending elevated permissions → grant → call, reject/revoke, session vs shared scope, and the "not served" fact when no toolhost serves active DB tools; it also pins the forge refusal and hot-add without a restart.

**What remains, and is deliberately not in this loop:**

- **Each call is a shell + CLI round trip.** The typed `tools` sixth import was rejected as not a clean design ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)); the bridge is the call path and the five imports stay final.
- **Capability grants are the boundary, not publishing rights.** A model proposes only through `limes_control`/`tool.propose`; it cannot self-grant, widen scope, edit grants/rows/DB, reject/revoke or start a toolhost. Pure-compute tools auto-activate under explicit policy (session default; `LIMES_TOOL_AUTO_GLOBAL=1` allows shared); any capability needs a person grant. Person-configured MCP servers cover external/manual artifacts; `limes_control`/`limes_tool_*` are reserved.
- **Builder is `limes:code-moonbit`; toolhost is DB-free and managed locally by the console.** `limes:dev` has neither forge nor MoonBit. Locally the console starts/stops/restarts the `limes-toolhost` container from the dedicated image; it reads the active directory and its own state file, writes only `<home>/tools/state/idempotency.json` (`/state`), and never `console.db`. A toolhost outage is an MCP upstream error, not a session failure; no health reconciliation. An unavailable toolhost (missing image, stopped, or K8s without the Deployment) leaves active tools registered/granted but unserved (`served: false`).
- **Local-first MCP needs the console's internal URL/token and a reachable console** (`LIMES_LAUNCHER_MCP_INTERNAL_URL`, `LIMES_MCP_INTERNAL_TOKEN`); registries and secrets are configured in the console, and the managed toolhost is reachable as the gateway sees it (`http://limes-toolhost:19876`). The UI has **Providers**, **MCP**, **Skills**, **Toolhost**, **Secrets** and **Retention** views beside **Proposals**, and a read-only **Tools** artifacts panel. No enabled MCP server leaves external/manual servers absent while DB tools and `limes_control` follow their settings.
- **A separated sandbox still breaks networked MCP** (the bridge needs the gateway reachable from the command; local/Compose/Kiri share the agent network namespace; a structurally separated sandbox needs the broker deferred in [limitations](limitations.md)). **No marketplace, OCI publication or per-session sidecar:** distribution is a DB `mcp_servers` row with `artifact` metadata or the DB-backed proposal store ([ADR 0019](adr/0019-oci-artifact-distribution.md)); per-session sidecars are future ([ADR 0018](adr/0018-toolhost-lifecycle.md)).

## Model-proposed tools (ADR 0033, Phase 1)

Phase 1 tool sedimentation ([ADR 0033](adr/0033-model-proposed-tool-sedimentation.md)) lets a model explicitly propose a tool it built and tested; the environment validates it and the person grants or denies capabilities. It adds no typed import: `tool.propose` is an MCP tool on the console-synthesized `limes_control` server, reached through `limes-mcp → gateway → console`. The person acts in the **Proposals** view (v0.19.1) or via `/api/tool-proposals`; both call the same endpoints.

### `limes_control` and `tool.propose`

- The console synthesizes `limes_control` when proposals are enabled (`LIMES_TOOL_PROPOSALS`; default on) and it knows its own URL (`LIMES_LAUNCHER_MCP_INTERNAL_URL`, trailing `/` trimmed; empty = not offered). URL `<self_url>/mcp`; single tool `tool.propose` with inputSchema `{"type":"object","properties":{"manifest_path":{"type":"string"}},"required":["manifest_path"]}`, allowed for every session.
- `POST /mcp` (exact console route, not `/api/*`; non-POST is 405 with `Allow: POST` after auth) accepts JSON-RPC 2.0 from the gateway. Auth: `Authorization: Bearer <LIMES_MCP_INTERNAL_TOKEN>` plus `x-limes-session-id: <session>`; the gateway sends that header only for the `limes_control` lease (`session_header: true`). Missing/wrong auth → HTTP 401 with `WWW-Authenticate: Bearer`; missing/invalid session header → HTTP 400 JSON error; nonexistent session → HTTP 403 JSON (not a JSON-RPC error). The model cannot choose/spoof the session.
- Supported call: `method="tools/call"`, `params.name="tool.propose"`, `params.arguments` with string `manifest_path` relative to the session work copy (`<home>/ephemeral/<session>/work`), e.g. `limes-mcp call limes_control tool.propose '{"manifest_path":"dist/tool.manifest.json"}'`.
- Success: HTTP 200 with JSON-RPC `result.content[0].text` JSON fact `{"candidate":{"id","name","version","status","scope","session_id","requested_permissions"},"auto_activated": <bool>, "message": "..."}`. Pending = capabilities need a person grant; active = active (session/shared). Validation/policy/limit failures → JSON-RPC `-32000` with reason; unknown method `-32601`; unknown tool/arguments `-32602`; invalid request shape `-32600`. Only `tools/call` is accepted (`initialize`/`tools/list` → `-32601`). Other failures append `tool_propose_denied` and write no rows. With `LIMES_TOOL_PROPOSALS=0`, `/mcp` answers 200 with `-32000` `{"jsonrpc":"2.0","id":…,"error":{"code":-32000,"message":"tool proposals are disabled on this console (LIMES_TOOL_PROPOSALS)"}}`; existing DB tools serve.
- `limes-mcp` is unchanged: `limes_control` is an ordinary catalog server to it.

### Validation, limits and host-owned layout

The console reads only the session's host-owned work copy, validates, and copies the artifact
to host-owned `<home>/tools/`; nothing is read from the agent-writable session record. Since
ADR 0037 wave 5 the validation and the candidate/active store live in
`console/durable/tools.mbt` (moved from `console/launcher/tools.mbt`; imports no core/repo, no
DB and spawns nothing; only `async/process` is test-only for mode checks). The server's
`tool_control.mbt` calls `@durable` for the store/types/constants and `mcp_registry.mbt` calls
`@durable.tools_active_nonempty`; capability policy, grants, enable/disable and active
selection stay in server/core facts.

```
<home>/tools/candidates/<tool_id>/tool.manifest.json + <entry>.wasm   # proposal record
<home>/tools/active/<name>/tool.manifest.json + <entry>.wasm          # materialized active set
```

`tool_id` is `tl_<24 lowercase hex>`; the active directory is named exactly the tool name
(`[a-z0-9_.-]`). Dirs are `0755`, files `0644` so the toolhost (a different uid) can read
them; the agent cannot write `<home>/tools/`. Manifests and artifacts carry no secrets.
**Store ownership and Freehand (ADR 0037 wave 5; wave 6 active-dir outbox):** `console/durable/tools.mbt` is the only
production writer of candidates/active, and only at explicit validated boundaries (proposal
store, auto/person activation, DB-first revoke, startup/reconciler full sync); `read_tool_candidate_artifact` reads/validates a candidate for operator grant (no writes) and `sync_active_tools` performs the full idempotent sync of `<home>/tools/active/` from DB active tools + candidates (wave 6). The model cannot write the store directly (it only gets its ephemeral work copy and the proposal/control route). The toolhost stays runtime and
reads `<home>/tools/active` read-only; the launcher no longer owns tool artifacts. Manifest/
digest/size/symlink validation is environment fact-checking; no auto-capture, auto-grant or
auto-activation behavior changes and no new model route, prompt or capability is added by the
move. **Active dirs are now the second outbox-backed projection (`sync_tool_active`, target `tools/active`):** DB active tool rows decide the desired set; candidates are authority for artifact bytes and a candidate manifest `name` must equal the desired active name (mismatch is a per-tool error with last-good preserved, other tools proceed); active dirs are derived/non-authoritative; per-tool sync failures preserve the last-good active dir and leave a failed fact; no candidate deletion. Active-dir mutations/syncs serialize on the process-local `tool_active_lock`. **Debt / residual risks:** manifest validation lives with the durable store rather than core (core policy/validation placement target); a persistently failing active-dir removal can leave a stale revoked dir (including a hot-reloading toolhost serving it until a boundary/reconcile succeeds); last-good bytes for a DB-active tool can still be served while its candidate read fails; `lstat` errors other than not-found are treated as `Unknown`/absent (EACCES/EIO; a sync could mark done with inaccessible remnants); a failed startup sync does not block the lazy toolhost rule (stale dirs may keep/start it); candidate read is lstat-then-read (TOCTOU); the toolhost scans hidden/symlinked entries (pre-existing); the pre-existing toolhost start/stop-before-row gap remains; no cross-process lock; the remaining main file store is still in `console/launcher` (Phase 2 not complete).

Validation rejects with a clear fact and never truncates:

- Session and relative manifest path: no absolute path, NUL, `..` or empty segment; regular files only, no symlinks; the session work dir must exist.
- Manifest ≤ 262144 bytes (256 KiB); Wasm 1–33554432 bytes (32 MiB).
- Manifest mirrors `schemas/tool-manifest.v1.json`: exact top-level keys only — `schemaVersion=1`, `name` matching `^[a-z][a-z0-9_.-]{0,63}$`, non-empty `version` ≤ 64 chars, `description` ≤ 4096 chars, plain `.wasm` `entry` filename with no separators (resolved against the manifest dir; forge writes `tool.wasm`), `runtime: "moonrun-v1"`, object `inputSchema`, `permissions` object with only `fs`/`net`/`env`/`process` object values, `sourceSha256` and `wasmSha256` 64 lowercase hex, optional object `builder`; no other top-level keys. `sha256(wasm bytes)` must equal `wasmSha256`.
- `permissions_empty` is true only when the full permission grammar is empty: `fs.read`/`fs.write`, `net.dns`/`net.connect`/`net.bind`, `env.from_host`/`env.required_from_host` are empty/absent arrays; `env.set` empty/absent object; `process.spawn` absent or false; no other keys/values. `{}` and forge's full empty object are empty; any non-empty value or unknown top-level/subkey (e.g. `env.read`, `exec`, `fs.extra`) is capability-bearing and needs a grant. Forge emits the full empty object, so a forge-built pure-compute tool auto-activates.
- Quotas: ≤ 200 live (pending+active) tools, ≤ 64 pending; one live tool per name; one row per `(name, version)`. Collisions/exhaustion are rejected with clear messages (`tool limit reached: at most 200 live tools (pending + active) are allowed`; `pending tool limit reached: at most 64 pending proposals are allowed`; live name collision reports existing status; duplicate `(name, version)` reports already proposed). Invalid proposals are not stored; they append `tool_propose_denied` (no tool id; session and reason in detail) and return the error; no tool/build rows.
- Artifacts are copied to the candidate dir first. A valid proposal inserts tool + build rows and appends `tool_proposed`; the auto path also materializes active, inserts the grant and appends `tool_activated`. Failure after the copy removes candidate/active dirs and reports the error (best-effort rollback; no half state). A grant materialization failure rolls back to pending with no grant and no active directory.

### Auto-activation, pending and grants

Three facts are kept separate:

| fact | who decides | where |
|---|---|---|
| the proposal (artifact, name, version, requested permissions) | model | `tools`, `tool_builds`, candidate files |
| the capability grant (requested permissions approved, or auto for empty) | environment policy / person | `capability_grants` |
| the execution (Wasm in the local toolhost) | environment | toolhost, per materialized manifest |

- **Pure-compute tools** (`permissions_empty`) auto-activate: status `active`, grant row `grant_kind='auto'`, `granted_by='auto'`, `capabilities_json` = requested (empty) permissions, scope from the configured policy. Default scope **session**; `LIMES_TOOL_AUTO_GLOBAL=1` pre-authorises empty-permission tools as **shared**. The model cannot choose or widen scope.
- **Tools with any requested capability** stay `pending` (scope `session`, proposing session, no active directory) until the person grants; body `{scope?: "session" | "shared"}` defaults to `session` (`shared` allowed). Phase 1 grants the requested set in full; partial narrowing and effective manifests are Phase 2. `granted_by` is the person label (`LIMES_PERSON_LABEL`); `grant_kind='person'` records that person grant. (Migration v4→v5 rewrites any legacy `operator` value to `person`.)
- Person `reject` (pending) or `revoke` (active): revoke is **DB-first** and serialized on the process-local `tool_active_lock` — active-status check, grant revocation/DB commit, then the derived active-dir sync (removing the revoked tool's directory; a sync failure warns, keeps the revoked fact, leaves a failed `sync_tool_active` row and may leave a stale dir until a boundary/reconcile succeeds). A concurrent grant/revoke sees the committed state (one succeeds, the other gets `409`). Model sessions cannot list/manage grants, reject, revoke, edit rows or `mcp_servers`; they see their catalog and tool results.
- **Auto-activation = registered and granted; callability is separate.** Active DB tools are listed/callable only when a toolhost serves them: the console-managed local `limes-toolhost` container is running, or an external `LIMES_TOOLHOST_URL` is set. When neither holds they remain active in DB with `served: false`, are absent from every catalog, and a gateway lease for them is HTTP 403; the proposal message carries a "not served" fact (no toolhost URL / toolhost not running) — an observation, not an error.

### Person API and control events

All routes require the person bearer token and follow existing `/api` auth, `Allow`, 405, 404, 409 and 500 conventions; responses contain no filesystem paths, manifest text or secrets. The three proposal POSTs return **200** `{"tool": view}` (no 201/204); unknown ids 404, state conflicts 409, bad body/scope/session 400, store/materialize failures 500.

| method(s) | path | behaviour |
|---|---|---|
| GET, HEAD | `/api/tool-proposals` | all DB tools, newest first: `{"tools":[view...]}` |
| GET, HEAD | `/api/tool-proposals/{id}` | one tool: `{"tool": view}`; unknown 404 |
| POST | `/api/tool-proposals/{id}/grant` | body `{scope?: "session"\|"shared"}`; empty/`{}` = `session`; pending only; 200 `{"tool": view}`; unknown 404, not pending 409, bad body/scope/session 400, candidate read/materialize failure 500 (rolls back to pending, no active dir change to other tools), DB failure 500 with DB-derived active-dir rollback; pending check → candidate read → pre-materialize → DB activation → active-dir sync run under the process-local `tool_active_lock`, so a concurrent second grant gets 409 and the winner keeps a consistent active dir/outbox |
| POST | `/api/tool-proposals/{id}/reject` | optional body `{reason?}`; pending only; 200 `{"tool": view}`; unknown 404, not pending 409 |
| POST | `/api/tool-proposals/{id}/revoke` | `{}` or empty; active only; 200 `{"tool": view}`; unknown 404, not active 409; DB-first under `tool_active_lock` (DB failure leaves active dir untouched/500; committed revoke with sync failure still 200, catalog removes tool when refresh succeeds, failed sync row retried) |

`view` is `{id,name,version,description,status,scope,session_id,requested_permissions,
validation,created_at,activated_at,revoked_at,served}`; `validation` is the parsed build
validation JSON (or null), and `served` is true only for an active tool when a toolhost serves
DB tools: the managed local container is running, or `LIMES_TOOLHOST_URL` is set (external).
`GET /api/tools` remains the artifact view over DB `mcp_servers` rows carrying `artifact`
metadata; DB-proposed tools are listed and managed only through `/api/tool-proposals`.

Person actions append `control_events` with the person label as actor; malformed bodies and unknown ids do not audit. Actors: `session:<sid>` (`tool_propose_denied`/`tool_proposed`), `auto` (auto-activation/auto-rejection), the person label (`LIMES_PERSON_LABEL`; proposal actions). A grant writes `tool_granted` then `tool_activated`; reject's optional reason goes in `tool_rejected` detail; candidates remain on pending/reject/revoke, while revoke removes the active directory through the DB-first derived sync (stale-dir residual risk above). `control_events` is append-only and **separate from the 25 `console_audit` actions**; its six Phase 1 actions are `tool_propose_denied`, `tool_proposed`, `tool_activated`, `tool_granted`, `tool_rejected`, `tool_revoked`. Per-call evidence stays in the gateway ledger and toolhost; no "used"/"liked" claim is stored.

### Person Proposals view (v0.19.1)

The console UI's **Proposals** view (`#proposals-toggle` in the sidebar beside Tools/Projects → `#proposals-view`, "Tool proposals") is the person UI over the same `/api/tool-proposals` endpoints. It is separate from the read-only **Tools artifacts** panel (`#tools-view` / `GET /api/tools`, unchanged) and does not rank. The list loads on open/Refresh; while the view is closed the session-list poll refreshes a pending badge from `GET /api/tool-proposals`, and opening, in-view **Refresh** and successful actions refresh `GET /api/toolhost` before loading the list (the list is never refetched by background polling while the view is open, so drafts survive; an open waits for an in-flight toolhost refresh):

- **Cards** show name/version, status badge, description, proposing session, requested capabilities (compact JSON, or `none (pure compute)` when effectively empty; unknown keys capability-bearing), validation presence, and created/activated/revoked times (only what the API sent; no invented rejection time).
- **Pending** cards offer a grant scope (`session (this session)` by default when `session_id` is non-null, else forced `shared (all sessions)`), an optional reject reason, **Grant capabilities** (`POST .../grant` `{"scope":...}`) and **Reject** (`{"reason": <trimmed>}` if non-blank, else `{}`). **Active** cards offer **Revoke** (`POST .../revoke` `{}`) and the served fact ("Served" or "Not served: start the toolhost from the Toolhost view"); active-but-unserved is a fact, not an error. Rejected/revoked cards are read-only; no edit form, ranking, auto-grant or bulk approval.
- Success reloads the list with an ok notice; errors keep the card, scope and reason, do not reload, and show the API/network error; 401 returns to the token form. In-flight actions disable every card control and **Refresh** (buttons **Granting…** / **Rejecting…** / **Revoking…**). Drafts are keyed by proposal id and survive refresh/reloads/polling. Opening Proposals closes Tools/Files/Projects/registries; selecting a session closes it.
- **Freehand copy:** model-proposed tools come from a builder session via `limes_control`/`tool.propose`, pure-compute tools auto-activate, capability requests wait for the person's grant, and "You grant capabilities and safety, not whether the abstraction is worth keeping. No tool is selected or injected automatically." The view does not rank, recommend, auto-grant or judge the abstraction.

DOM ids: `#proposal-<i>` (`data-id`/`data-name`/`data-status`), `#proposal-{session,permissions,validation,times,scope,reason,grant,reject,revoke,served}-<i>`. Test coverage and CSS (Luna CSS Style API since v0.19.3; Proposals was the v0.19.2 pilot) are in [ui/README.md](../ui/README.md) and the [v0.19.3](releases/v0.19.3.md), [v0.19.2](releases/v0.19.2.md) and [v0.19.1](releases/v0.19.1.md) release notes; the API remains available for automation and shares these status/error rules.

### Serving, catalogs, environment and gateway

- **Per-tool URLs.** Locally the managed `limes-toolhost` container serves `http://limes-toolhost:19876`; active DB tool `word_count` is catalog server `limes_tool_word_count`, URL `http://limes-toolhost:19876/mcp/word_count`, with one tool and its artifact metadata. With an external override `LIMES_TOOLHOST_URL`, the same path applies under that base. `allowed_sessions` is `[session_id]` for session scope and unrestricted for shared; DB tools are independent of the `mcp_servers` allowlists.
- **Per-session catalogs.** The console writes `<home>/mcp/catalogs/<session>.json` at startup, before a session launches, on every effective-control change (MCP server create/update/delete; DB tool activate/grant/reject/revoke), and on demand from `/internal/mcp/lease` or `/internal/mcp/policy`; existing sessions' catalogs are rewritten. The agent's `LIMES_MCP_CATALOG` points at its own file; `<home>/mcp/catalog.json` stays the global default. The gateway's lease/policy stays authoritative.
- **Reserved names.** Person-created MCP servers may not be `limes_control` or start with `limes_tool_` (API validation refuses them); DB tools use `limes_tool_<name>`. Proposal names are not reserved-checked: a proposed `limes_control` becomes `limes_tool_limes_control`; only `mcp_servers` enforces reserved names.
- **Gateway lease.** `POST /internal/mcp/lease` special-cases `limes_control`: with proposals on, self URL set and the session allowed, it returns the console's `limes_control` URL, internal bearer token, `auth_header: "authorization"` and `"session_header": true`. The gateway sends `x-limes-session-id` (from its session config) only when that flag is true; no other lease carries it, and caller headers are not forwarded. With proposals off or no self URL, the lease is 403 `tool proposals are disabled on this console (LIMES_TOOL_PROPOSALS)` or `the console control server is not configured (LIMES_LAUNCHER_MCP_INTERNAL_URL is unset)`. For a DB `mcp_servers` row with `credential_ref`, the lease resolves the secret file in the console secret store and returns its value; no credential means no auth header.
- **Once per deployment, not per tool.** Locally the console starts the managed toolhost once; the console syncs the derived active directories (outbox-backed `sync_tool_active`, wave 6) and rewrites catalogs. No per-tool restart or registry edit.

Environment and config:

| variable | default | meaning |
|---|---|---|
| `LIMES_TOOLHOST_URL` | empty (managed local container) | **external override** only: base URL of a hand-run/external toolhost, e.g. `http://limes-toolhost:19876` (trailing `/` trimmed); when set the console reports mode `external` and does not start/stop a container |
| `LIMES_TOOLHOST_IMAGE` | `limes-toolhost:dev` | image for the managed local `limes-toolhost` container (a published tag such as `ghcr.io/xudaotutou/limes-toolhost:0.21.2` works) |
| `LIMES_TOOL_AUTO_GLOBAL` | off | `1`/`true`/`yes`/`on` lets empty-permission tools auto-activate as `shared`; otherwise auto-activation is `session` scope |
| `LIMES_TOOL_PROPOSALS` | on | `0`/`false`/`no`/`off` disables the `limes_control` server and `/mcp` proposals; existing DB tools still serve |
| `LIMES_LAUNCHER_MCP_INTERNAL_URL` | empty | console self URL used for `limes_control` and leases (e.g. `http://limes-console:18991`); empty = control server not offered |
| `LIMES_MCP_INTERNAL_TOKEN` | — | internal bearer token for `/mcp`, `/internal/mcp/*` and `/internal/provider/lease`; never the person token |
| `LIMES_CONSOLE_SECRETS_DIR` | `<home>.secrets` (`/config/secrets` locally) | directory of secret files referenced by `credential_ref`; DB holds ids only; outside `<home>` |
| `LIMES_MCP_CONFIG_FILE`, `LIMES_MCP_SECRETS_DIR` | — | **removed** (old file-based registry/secrets); no longer read by the console |

`limes-console start` forwards `LIMES_PERSON_LABEL` (when set), `LIMES_TOOLHOST_IMAGE`, `LIMES_TOOLHOST_URL` (when set), `LIMES_TOOL_AUTO_GLOBAL` and `LIMES_TOOL_PROPOSALS` into the console container, sets `LIMES_CONSOLE_SECRETS_DIR=/config/secrets`, and sets the internal URL/token; it does not forward unrelated variables.

### Person workflow

1. **Build and test** in a `limes:code-moonbit` session with `shell` and `forge`.
2. **Let the model propose** (`tool.propose`): pure-compute tools auto-activate; capability requests stay pending.
3. **Grant/reject/revoke** in **Proposals** or `/api/tool-proposals` (capability authority, not abstraction judgment); active tools show **Served**/**Not served**.
4. **Serve:** locally the console manages the `limes-toolhost` container (start/stop/restart in the **Toolhost** view or `/api/toolhost`); if the image is missing, build it with `just image-toolhost` or set `LIMES_TOOLHOST_IMAGE`. For a hand-run/external toolhost, set `LIMES_TOOLHOST_URL`. `LIMES_TOOL_AUTO_GLOBAL=1` only for shared pure-compute tools.
5. **Call** via `limes-mcp list`/`call`; add external/manual servers in the **MCP** view or `/api/mcp-servers` with their tool list.

### Security, Freehand and Phase 1 non-goals

The credential boundary: provider/MCP credential values live in the console secret store and reach only the gateway through an internal lease (and the console's own bounded `tools/list` discovery). `console/durable/secrets.mbt` is the sole production secret-value reader/writer (ADR 0037 wave 5): writes/deletes happen only from the person-authenticated registry API; reads only through core's `SecretReadPort` for leases and person-triggered discovery; values never enter `console.db`, audit, logs, argv, catalogs or error sentences; the stable missing/invalid-id/symlink/non-regular/no-dir errors omit the secret-file path, while some underlying `x/fs` errors may include the operation path and secret-directory setup errors quote `<secrets_dir>`; there is no new route, tool or model capability and the model cannot call it. The console holds the internal MCP token; the toolhost has no DB, compiler or key; manifests/artifacts/DB carry no secrets; `x-limes-session-id` only reaches the console's control server; the toolhost stays on the private network because it executes artifacts. The console remains the only writer of `console.db`; the toolhost reads only the materialized active directory.

**Freehand check** ([ADR 0033 §Freehand check](adr/0033-model-proposed-tool-sedimentation.md#freehand-check)):

- **Model decides strategy:** whether an implementation is worth keeping, what to propose, which tools to call and whether to retry after rejection; no capability-gap counter, automatic capture of successful shell commands, `reusable` flag on ordinary calls, planner/compactor/scheduler or host-side auto-proposal.
- **Environment supplies facts and bounds:** validation results, capability denials, quotas, pending/granted states and "not served" are facts, not hidden prompt policy; no per-command/per-file approval; the host never rewrites the model's source or artifact.
- **Capability authority stays with the person/environment:** the person grants/denies/revokes capabilities; the model cannot self-grant, widen scope or edit grants; pure compute is pre-authorised only by explicit policy (`LIMES_TOOL_AUTO_GLOBAL`, default off); the person's action is never a judgment that the abstraction is worth keeping.
- **Host records are host-owned facts:** tools/builds/grants/control events and artifacts sit under the console's DB/state root, outside agent-writable paths; no secrets; no sixth import. Since wave 5, candidate/active files are written only by `console/durable/tools.mbt` at explicit validated boundaries; wave 6 makes the derived active dirs the second outbox-backed projection (`sync_tool_active`, target `tools/active`): DB active rows decide the desired set, candidates are authority for artifact bytes, active dirs are derived/non-authoritative, last-good dirs are preserved on per-tool failure, and the toolhost reads `active/` read-only. Revoke is DB-first; a persistently failing removal can leave a stale dir a hot-reloading toolhost may still serve until a boundary/reconcile succeeds; last-good bytes can still be served while a candidate read fails; `lstat` errors other than not-found are treated as `Unknown`/absent; a failed startup sync does not block the lazy rule; candidate read is lstat-then-read (TOCTOU); the toolhost scans hidden/symlinked entries (pre-existing); the pre-existing toolhost start/stop-before-row gap remains; active-dir work is serialized by a process-local lock only (one console process per home, no cross-process lock); manifest validation sits in durable rather than core (placement debt).
- **Secret store (wave 5):** `console/durable/secrets.mbt` is the only production value reader/writer; the person writes/deletes through the authenticated registry API; reads happen only through core's `SecretReadPort` for leases and person-triggered discovery; no model route/tool/capability, no new mount; values never in DB/audit/logs/argv/catalog/errors; the stable missing/invalid-id/symlink/non-regular/no-dir errors omit the secret-file path (some underlying `x/fs` errors may include the operation path and directory-setup errors quote `<secrets_dir>`).
- **Model-facing visibility:** the catalog is read-only discovery; per-session catalogs show only allowed tools; no hidden executor substitution or automatic escalation.
- **Evidence and limits:** all control transitions are audited; limits reject clearly and never truncate; artifacts stay digest-bound; rejected/revoked tools remain facts.

**Phase 1 explicitly does not do:** auto-deopt, shell fallback, executor routing; session-workspace/filesystem tools; capability-grammar v2, partial narrowing or effective manifests; `value_ref`/secret broker; multi-node; OCI signing/marketplace; tool version upgrade/rollback beyond one row per `(name, version)` and one live name; automatic tool use, recommendation, prompt injection or usage claims.

## Artifact metadata and `GET /api/tools`

`GET /api/tools` remains the artifact view over DB `mcp_servers` rows carrying `artifact` metadata; model-proposed DB tools are managed through `/api/tool-proposals` (see [Model-proposed tools](#model-proposed-tools-adr-0033-phase-1)), not here. A person-configured MCP server that fronts a local Wasm tool carries the optional `artifact` object, recording ADR 0017 §4 metadata on the same `mcp_servers` row as the server (no second registry). `POST /api/mcp-servers` accepts this shape; `limes-toolhost register --print` prints the same fields from `dist/tool.manifest.json` (digest-checked) for manual transcription:

```json
{
  "name": "limes_tools",
  "url": "http://127.0.0.1:PORT/mcp",
  "auth_header": "",
  "tools": [{"name": "hello_tool", "description": "hello", "inputSchema": {"type": "object"}}],
  "artifact": {
    "name": "hello_tool",
    "version": "0.1.0",
    "description": "A tiny tool artifact used by the offline tests",
    "runtime": "moonrun-v1",
    "inputSchema": {"type": "object", "properties": {}},
    "permissions": {"fs": {"read": [], "write": []}},
    "sourceSha256": "<64 lowercase hex>",
    "wasmSha256": "<64 lowercase hex>",
    "visibility": "shared"
  }
}
```

Required: `name`, `version`, `description`, `runtime`, `sourceSha256`, `wasmSha256`; `inputSchema` defaults `{}`, `permissions` `{}`, `visibility` `"shared"`. If present, `artifact` must be an object with the manifest identity: `runtime` exactly `moonrun-v1`; both digests 64 lowercase hex; `name` starts lowercase ASCII and continues letters/digits/`_`/`-`/`.` (≤64); `version` non-empty; `description` a string (may be empty); `visibility` `shared` or `session`; artifact `name` unique across `mcp_servers`. `visibility` is display metadata and never an authorization source: `sessions` is the allowlist that governs leases and catalogs, so a `session` artifact with no allowlist is still available to every session. A server row's otherwise-valid `artifact` may be omitted; a server without `artifact` is not listed by `GET /api/tools` and is still governed by its `sessions` allowlist. A create/update with an invalid artifact is refused (`400`), and an `artifact.name` already used by another enabled server is refused (`409`), keeping the prior row; unknown extra fields are ignored. The person's `tools` list may be `[]`; **Discover tools** can fill it later. The MCP form exposes the artifact as an optional **Artifact JSON** textarea (blank clears an existing artifact on edit).

The allowlist check that feeds `lease`, the policy/catalog JSON and `/internal/mcp/policy` is the only authorization:

- no allowlist: every session may use the server;
- an explicit allowlist: only the listed sessions may use it.
`visibility` (`shared`/`session`) is shown in `/api/tools` but does not change this.

`GET /api/tools` (and `HEAD`; `POST`/`DELETE` are 405 with `Allow: GET,HEAD`) requires the person bearer token and is read-only. It lists `mcp_servers` rows carrying `artifact` metadata; no such rows (or a disabled MCP control) returns `{"tools":[]}`.

```json
{"tools": [
  {"name": "hello_tool", "version": "0.1.0",
   "description": "A tiny tool artifact used by the offline tests",
   "runtime": "moonrun-v1", "inputSchema": {"type": "object", "properties": {}},
   "permissions": {"fs": {"read": [], "write": []}},
   "sourceSha256": "…", "wasmSha256": "…", "visibility": "shared",
   "server": "limes_tools", "allowedSessions": null}
]}
```

`server` is the `mcp_servers` row's name. `allowedSessions` is the explicit allowlist array when present and `null` when no allowlist (`shared` for all sessions). The response never includes the server `url`, `auth_header`, `credential`, the secret store, file paths or the console token.

## The gateway route

`POST /mcp/<server>/<tool>`, added to `gateway/src/main.mbt`:

- A server is configured when `LIMES_MCP_<SERVER>_URL` is set (console-less env relay) or when the console leases it. With no key variable it is called unauthenticated (public MCP endpoint). Unset URL → **404** `{"error":{"message":"gateway: MCP server '<name>' is not configured"}}`; the message never mentions another server's configuration or key.
- `LIMES_MCP_<SERVER>_KEY` or `LIMES_MCP_<SERVER>_KEY_FILE` (contents, trailing newline trimmed) is the credential, added as `Authorization: Bearer <key>` by default; `LIMES_MCP_<SERVER>_AUTH_HEADER=x-api-key` sends the key verbatim under that header. On the console lease path the auth header name and value come from the `mcp_servers` row and its referenced secret.
- The body has two shapes; the JSON-RPC envelope is always rebuilt here, so the gateway is the single protocol speaker:
  - `{"jsonrpc":"2.0","id":...,"method":"tools/call","params":{"name":"<tool>","arguments":{...}}}` (what `limes-mcp` sends; `params.name` must match the path),
  - `{"arguments": {...}}` — shorthand for `curl` and hand-written callers.
- Upstream headers: `Content-Type: application/json`, `Accept: application/json, text/event-stream`, plus the credential. For the console's `limes_control` lease (`session_header: true`) only, the gateway also adds `x-limes-session-id: <LIMES_SESSION_ID>` from its own session config; external/person-configured/DB-toolhost leases never get it, and a caller-supplied header is not forwarded. All other lease JSON is unchanged.
- **2xx is passed through unchanged** (status, content-type, body). **Non-2xx becomes this gateway's error JSON** with the upstream's message when it sent one; 502 when the upstream is unreachable.
- No upstream timeout in Phase 1; the client's timeout bounds how long the model waits, and the ledger line is written when the upstream finishes (see Phase 2).

What the gateway actually forwards, captured from `tests/mock_mcp.py`:

```
POST /mcp/github/search_code        (gateway receives)
{"jsonrpc":"2.0","id":1796971937124,"method":"tools/call","params":{"name":"search_code","arguments":{"q":"needle"}}}

POST http://127.0.0.1:<mock>/ok    (gateway sends upstream)
authorization: Bearer sk-mcp-secret-demo
accept: application/json, text/event-stream
content-type: application/json
{"jsonrpc":"2.0","id":1796971937124,"method":"tools/call","params":{"name":"search_code","arguments":{"q":"needle"}}}
```

## The ledger

MCP calls append to the same `$LIMES_AUDIT_FILE` as model calls, because the ledger shows everything the model caused. Tokens are 0 and cost is null: the spend happened at a provider this gateway is not billing. A real line (with the audit chain's `prev`/`hash`):

```json
{"ts":1796971937,"model":"mcp:github/search_code","input_tokens":0,"output_tokens":0,"cached_tokens":0,"cost_usd":null,"status":200,"duration_ms":2,"prev":"0000…0000","hash":"a435e144…377b"}
```

A failed call records the upstream status and its message in `error`; a call to an unconfigured server is refused before any upstream request and is not ledgered. `jq -c 'select(.model|startswith("mcp:"))' usage.jsonl` is the audit query for "the model also called external tools".

## Deployment

The catalog is read-only in the agent; the credentials are in the console secret store (or the gateway env in a console-less run).

- `deploy/compose.yaml`: console-less single-session path — agent gets `LIMES_MCP_CATALOG=/mcp/catalog.json` and mounts `${MCP_CATALOG_DIR:-./deploy/mcp}:/mcp:ro`; the gateway has commented examples (`LIMES_MCP_GITHUB_URL`, `LIMES_MCP_GITHUB_KEY_FILE`) and mounts `${MCP_SECRETS_DIR:-./deploy/mcp-secrets}:/mcp-secrets:ro` for file-form secrets. `deploy/mcp/README.md` has details.
- `deploy/kubernetes.yaml`: agent mounts an `emptyDir` named `mcp` at `/mcp:ro` (replace with a ConfigMap/PVC for a real catalog); gateway MCP variables are commented examples, including a `secretKeyRef` for the key.
- **Console-managed deployments (local/socket):** the console owns `mcp_servers` + the secret store and starts the managed `limes-toolhost` container (`LIMES_TOOLHOST_IMAGE`, default `limes-toolhost:dev`; released as `ghcr.io/xudaotutou/limes-toolhost`). The active dir is `<host_home>/tools/active`, mounted read-only at `/tools`, and `<host_home>/tools/state` is mounted read-write at `/state` with `LIMES_TOOLHOST_STATE=/state/idempotency.json` (the container runs as the launcher user; rootless Podman keep-id); the console reports status at `GET /api/toolhost`. `LIMES_TOOLHOST_URL` remains only an external override. **K8s toolhost lifecycle is out of scope this iteration:** on Kubernetes the toolhost stays the separately applied `deploy/toolhost-k8s.example.yaml` Deployment/Service mounting `limes-console-state` read-only for `--tools-dir`, with `LIMES_TOOLHOST_URL` set to the Service base URL (single-node Phase 1); the K8s example and its dev tag are unchanged. Recipe: [local-first](local-first.md#tools-wasm-tool-artifacts), [k8s/README.md](../k8s/README.md#tool-sedimentation-phase-1-adr-0033).
- `limes-mcp` is in the **agent** image on `PATH`: `just mcp-musl`, then `COPY target/x86_64-unknown-linux-musl/release/limes-mcp /usr/local/bin/limes-mcp` in `deploy/container/Containerfile`. The gateway image does not need it; where missing, mount it into the agent read-only.

Static-build check:

```sh
$ just mcp-musl
built target/x86_64-unknown-linux-musl/release/limes-mcp (844496 bytes, static)
```

## Tests

Console-managed MCP (ADR 0035), model-proposed tools (ADR 0033 Phase 1), the two-projection outbox/reconciler (ADR 0037 Phase 4a/4b) and the wave-5/6 durable secret/tool stores are covered at each boundary: `console/db` registry + `console/durable/{secrets,tools}` + `console/launcher/{skills,toolhost}` + `console/server/registries` (providers, MCP servers, write-only secrets, skill import, toolhost status), console `/mcp` and tenant/person API, gateway `session_header`, `limes-toolhost` directory mode, and `console/durable/secrets_wbtest.mbt`/`tools_wbtest.mbt` (6 + 11 tests; wave 6 adds validated candidate read/corruption/symlink refusals, full sync materialize/remove/idempotence, spec validation/last-good per-tool failure, and candidate-manifest-name mismatch as a per-tool error). The outbox/reconciler is covered by `console/db/outbox_wbtest.mbt` (10 tests: fresh v7, v6→v7 migration, six enqueue sites, activate/revoke enqueue two rows with the operation timestamp, rollback both ways including a failing second insert rolling the tool/grant/revocation and first row back, filters/counts/mark/limits), `console/repo/outbox_wbtest.mbt` (3 tests: constants, mapping/filtering/counts, mark-by-id, and tool two-row/per-action mark isolation) and `console/server/outbox_wbtest.mbt` (13 tests: routes/Allow/auth, GET validation, explicit-boundary marking and deleted-catalog repair, failed-write fact + reconcile repair, bounded/idempotent batches, unchanged MCP/tool/audit/toolhost facts, activation/revoke both rows done, forced active-dir sync failure after the DB commit as a failed fact repaired by reconcile, startup resolving a failed sync row, startup removing an orphan active entry with the baseline unchanged, startup recreating a missing active dir, and both projection actions in one bounded batch in id order); `console/server/tool_control_wbtest.mbt` (9 tests; +3: operator grant reads/verifies the candidate through durable; concurrent double grant serializes to one 200/one 409 with consistent active dir and rows; a failed grant rolls back through DB-derived sync, repairing another active tool and removing the pending orphan). Wave 6 adds **16** tests in total (db +1, repo +1, durable +5, server +9). `tests/mcp_console_tests.sh` starts a real console, a mock MCP server, a keyless gateway and `limes-mcp` and checks leases, catalogs, reserved names, **person-triggered discovery** (`initialize` → `notifications/initialized` → `tools/list`, auth/session/protocol headers, pagination, SSE, JSON-RPC/401/no-credential/404 failures, disabled-server discovery, catalog refresh, audit) and fail-closed behaviour after the console is killed; `console/server/mcp_discovery_wbtest.mbt` pins the pure response/error/page parsing; `tests/tool_loop_tests.sh` runs the end-to-end person-configured MCP server + model-proposed loop; `tests/mcp_tests.sh` (`just mcp-test`) covers the gateway + mock server on loopback (catalog, JSON-RPC, credentials, ledger, failures/timeouts, with `crates/mcp/` unit tests). Other gates unchanged; totals: [README](../README.md), [verification](verification.md).

## Phase 2 (what is deliberately missing)

- **SSE / full Streamable HTTP client.** The gateway forwards SSE response bytes and the standard endpoint; the console's discovery parses JSON/SSE for its short `initialize` → `tools/list` probe and carries `Mcp-Session-Id`/`MCP-Protocol-Version` for that probe. The `limes-mcp` CLI is still one request per invocation and does not maintain a session across calls; a persistent/stateful client is next.
- **Automatic MCP discovery.** **Discover tools** is explicit and person-triggered (save, then click); there is no discovery on create, background refresh, periodic health check, or resource/prompt/notification discovery. `limes-mcp describe` prints stored `inputSchema`.
- **Host-native import — rejected, not pending.** Phase 1 keeps MCP at the command layer: no new host code or boundary. The typed `tools` sixth import ([ADR 0014](adr/0014-tools-capability.md)) was rejected when the tool loop closed ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)); `limes-mcp` is the call path and the five imports stay final.
- **Cancellation and gateway-side timeouts.** A client that times out leaves the gateway's upstream request running; the ledger line arrives late. Phase 2 ties upstream cancellation to the client connection and adds `LIMES_MCP_UPSTREAM_TIMEOUT_MS`.
- **OAuth-capable servers.** Static key/bearer credentials are implemented through the console secret store and lease; OAuth refresh-token custody and automatic refresh are not. Store a pre-exchanged access token as the server's secret for now.
- **Big responses.** The result is buffered in memory and printed; no streaming to the model and no size cap beyond the transport's.
- **K8s console management.** Local/socket toolhost lifecycle is console-managed; Kubernetes toolhost Deployment/Service management and skill delivery remain the next platform step (ADR 0035 explicitly leaves them out of v0.21.0).

## Console-owned registries and credentials (ADR 0035)

The single-person console owns the MCP server registry and credentials:

```text
console (person-only; console.db + <config>/secrets)
  mcp_servers / mcp_server_sessions   names, URLs, auth headers, tools, artifact metadata, allowlists
  secrets/<sec_…> (0600)               credential values; DB holds only credential_ref ids
        |
        | authenticated internal API (POST /internal/mcp/lease, /policy)
        v
per-session gateway
  verifies x-limes-session-token
  loads /mcp/<server> or /mcp/<server>/<tool>
  leases the server URL and credential from the console
  injects the auth header and forwards
```

Environment:

| variable | process | meaning |
|---|---|---|
| `LIMES_CONSOLE_SECRETS_DIR` | console | console-owned secret store (`<dir>/<sec_…>`, `0600`, dir `0700`; local `/config/secrets`); DB holds only `credential_ref` |
| `LIMES_MCP_INTERNAL_TOKEN` | console + gateway | service token for the internal lease API and the console control server |
| `LIMES_LAUNCHER_MCP_INTERNAL_URL` | console launcher | URL the gateway uses for the console (`http://limes-console:18991` on the socket stack; K8s uses the console Service); also the console self URL for `limes_control` |
| `LIMES_TOOLHOST_IMAGE` | console launcher | image for the console-managed local `limes-toolhost` container (default `limes-toolhost:dev`) |
| `LIMES_TOOLHOST_URL` | console | **external override** for a hand-run/external toolhost (`http://limes-toolhost:19876`); unset = managed local container; when set, mode is `external` |
| `LIMES_TOOL_AUTO_GLOBAL` | console | `1`/`true`/`yes`/`on` lets empty-permission tools auto-activate `shared` (default `session`) |
| `LIMES_TOOL_PROPOSALS` | console | default on; `0`/`false`/`no`/`off` disables `/mcp` proposals and `limes_control` |
| `LIMES_CONSOLE_INTERNAL_URL` | gateway | console base URL the gateway uses for the internal lease/MCP path (set by the launcher from `LIMES_LAUNCHER_MCP_INTERNAL_URL`) |
| `LIMES_CONSOLE_INTERNAL_TOKEN` | gateway | internal bearer token for that lease/MCP path (set by the launcher from `LIMES_MCP_INTERNAL_TOKEN`) |
| `LIMES_MCP_SESSION_TOKEN` | agent + gateway | opaque per-session capability token |
| `LIMES_SESSION_ID` | gateway | session id sent with a lease request; forwarded as `x-limes-session-id` only for the `limes_control` lease |

Removed: `LIMES_MCP_CONFIG_FILE`, `LIMES_MCP_SECRETS_DIR` (old file registry and secrets dir), `LIMES_CONSOLE_TOKEN_USER`. The gateway treats `LIMES_MCP_<SERVER>_*` as the fallback only for console-less runs; it uses the console lease when `LIMES_CONSOLE_INTERNAL_URL` is set. A call without the session token is refused; an unknown session/server/tool is refused before any upstream request.

The console writes the effective catalogs (DB `mcp_servers` + active DB tools + `limes_control`) to `<home>/mcp/catalog.json` and per-session `<home>/mcp/catalogs/<session>.json` (file I/O in `console/durable/mcp_catalog.mbt` behind core's `McpCatalogSink`); each agent's `LIMES_MCP_CATALOG` points at `/state/mcp/catalogs/<session>.json`. On the containerized local stack, `limes-console setup`/`start` mounts `/config` read-only and `<config>/secrets` read-write at `/config/secrets`, sets `LIMES_CONSOLE_SECRETS_DIR=/config/secrets`, `LIMES_LAUNCHER_MCP_INTERNAL_URL=http://limes-console:18991`, a fresh `LIMES_MCP_INTERNAL_TOKEN`, `LIMES_LAUNCHER_PROVIDER_LEASE=1` and `LIMES_TOOLHOST_IMAGE`; there is no `provider.key`, no registry/secrets mount and no `LIMES_MCP_CONFIG_FILE`. The console starts the managed `limes-toolhost` container (`--tools-dir /tools`); for explicit manifests or a hand-run toolhost, set `LIMES_TOOLHOST_URL`. Under `serve`/Kubernetes the environment configures state (K8s supports console provider leasing with no key Secret or the key-Secret form, and its console secret store is the `limes-console-secrets` PVC at `/config/secrets`; K8s toolhost lifecycle and skill delivery stay out of scope). Recipe: [local-first](local-first.md#tools-wasm-tool-artifacts).

`tests/mcp_console_tests.sh` starts a real console, a mock MCP server, a keyless gateway and `limes-mcp`, and checks the lease, standard `/mcp/{server}` route, wrong-token refusal and fail-closed behaviour after the console is killed.

## Phase 2 design

The Phase 1 relay is superseded by [ADR 0013](adr/0013-mcp-gateway.md); the durable shape is the console lease path described above (console owns registry/catalog/credentials/allowlist; gateway verifies an opaque session token and leases credentials; `POST /mcp/{server}` speaks standard JSON-RPC, legacy `POST /mcp/{server}/{tool}` stays a shorthand; `limes-mcp` is a reusable client library plus CLI). Out of scope for v1: stdio MCP servers, multiuser/RBAC, resources/prompts/sampling, automatic tool selection, and a typed host tool import ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)). The environment-key path is a console-less migration aid; explicit `tools/list` discovery is available on the console, while automatic/background discovery, OAuth refresh-token custody and a stateful SSE client remain next. New deployments should use the console lease path.
