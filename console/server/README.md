# console/server — the MoonBack adapter

The only package in the rewritten console that imports MoonBack. Every other console package
(`console/core`, `console/session`, `console/launcher`, `console/db`, `console/repo`,
`console/durable`) is HTTP-free, so the
web framework is isolated to this boundary and could be replaced without touching the control
plane's rules. The server writes **no files** and no launch/file-fact/human-file rows: those
are written by `console/launcher` through `console/repo`; it reads the launch/
audit state back through the launcher/repository (and uses `repo.control_db_path` to name
`<home>/console.db` in the stop-404 error). It is the composition root for ADR 0037: `build_state` installs the
repository-backed audit sink (`audit.mbt` → `@core.install_audit_sink`) so core's audit port still writes
the same append-only `console_audit` rows, the durable MCP catalog sink
(`install_durable_mcp_catalog_sink()`, mapping `@durable.mcp_catalog_sink()` onto core's `McpCatalogSink`)
and the durable secret read port (`install_durable_secret_read_port()`, mapping
`@durable.secret_read_sync`/`secret_health` onto core's `SecretReadPort`) — `console/durable` imports no
core, so the server does the mapping; `mcp_registry.mbt` loads provider/MCP/active-tool
records over `console/repo` and maps them to core records, and `durable_facts.mbt` exposes the
read-only `console/durable` facts as `GET /api/sessions/{id}/journal`. `outbox.mbt` exposes the
ADR 0037 Phase 4a/4b derived-projection outbox facts (`GET,HEAD /api/outbox`) and the strictly
person-triggered reconciler (`POST /api/outbox/reconcile`, handling `refresh_mcp_catalogs` and
`sync_tool_active`; load/sync failures are failed facts with 200, only outbox-table errors 500; no
toolhost start/stop, no DB facts/audit/journal); `mcp_registry.mbt` materializes the
derived catalogs at explicit boundaries when the effective control signature changed **or** an
open `refresh_mcp_catalogs` outbox row exists (the signature advances only after a successful
materialization; the global and per-session writes are both attempted and joined, so a partial
failure may leave one new file and the rows stay failed, repaired at the next boundary), marks the
open action rows done/failed through `console/repo` (DB mark failures warn only), and (wave 6) adds
`load_active_tool_specs`/`sync_tool_active_dirs`/`refresh_tool_active_dirs` and the package-level
**process-local** `@async.Mutex` `tool_active_lock` for the derived
`<home>/tools/active/` projection — full idempotent sync from DB active tools + candidates
(requiring each candidate manifest `name` to equal the desired active name; mismatch is a per-tool
error with last-good preserved), marked through `console/repo`, run at startup **before** the existing lazy toolhost start/refresh
check (self-locking; a failed startup sync does not block the lazy rule), after committed
activation/auto-activation and after DB-first revoke; `tool_control.mbt`
reads candidates through durable (the server's direct candidate `@fs` reader is removed),
acquires `tool_active_lock` **before** the pending/live status check and holds it across
candidate/pre-materialize, DB commit and active-dir sync + marks for grant, auto activation and
revoke (concurrent second grant → one 200, one 409; stale snapshot cannot re-materialize a revoked
tool or mark newer rows done), pre-materializes before DB, rolls a failed DB activation back
through a **DB-derived** active-dir refresh (pending orphan removed, other active tools preserved,
no blind remove-by-name; 500), syncs post-commit (a sync failure warns and leaves a failed fact, never
a post-commit 500; a later control-event/DB-read failure can still be 500) and
revokes DB-first (DB failure leaves the dir untouched and returns 500; a committed revoke with
sync failure returns 200, DB revoked, the catalog still removes the tool when its refresh
succeeds, and the failed `sync_tool_active` row is retried at startup/reconcile; stale-dir
residual risk if removal keeps failing — a hot-reloading toolhost may still serve it until a
boundary/reconcile succeeds, and a persistently failing removal also makes startup sync fail).
`outbox.mbt` runs the `sync_tool_active` group's load+sync+mark under the same lock. `initialize_registries` runs those startup explicit
boundaries (active-dir sync before the existing lazy toolhost rule, then catalog refresh) before
warning when pending+failed rows remain. There is no
background loop or automatic reconciler, and it never calls `POST /api/outbox/reconcile`. Retention handlers use
`@durable` (`candidates`/`prune`/`log_report`/`cutoff_for`/`EPHEMERAL_DIR`/`now_seconds`) and
`enforce_spend_quota` composes `@durable.read_usage_ledger` with `@core.sum_spend_text`; the MCP registry,
discovery and registry handlers keep calling core methods/`secret_*`, which route through the installed
ports. Its DB writes are P1b project CRUD:
`projects.mbt` inserts/updates/deletes project rows through `console/repo` for `/api/projects`
(audited through `console/core`), Phase 1 tool sedimentation: tool/build/grant/control-event
rows for `/mcp` and `/api/tool-proposals` through `console/repo`, ADR 0035 person registry
rows through `console/repo` for `/api/providers`, `/api/mcp-servers`, `/api/secrets`,
`/api/skills`, `/api/toolhost` (`registries.mbt`), the schema-v6 audit read API
`GET,HEAD /api/audit` (`audit.mbt`), and the outbox read/reconcile routes (`outbox.mbt`;
outbox enqueue stays in `console/db` inside the fact's transaction and transitions go through
`console/repo`), with artifact files written by
`console/durable/tools.mbt` (manifest validation + candidates/active), secret bytes by
`console/durable/secrets.mbt`, skill bytes by `console/launcher/skills.mbt`, the
retention sweep and derived MCP catalogs by `console/durable/{retention,mcp_catalog}.mbt`, and the managed
toolhost container by `console/launcher/toolhost.mbt` (the server writes no
files). Wave 5 moves the secret write/delete/`is_secret_id` calls and the tool-store/`tools_active_nonempty`
calls onto `console/durable` (server keeps `@launcher.now_seconds`/`random_id`/`sha256_hex`; the
launcher imports durable test-only). `console/core` production code does not import `console/db` and does no filesystem I/O
(ADR 0037); the server has **0** direct `@db` references (Phase 3 `console/repo`; `console/db` appears only
in its test-only manifest block), and `scripts/check-console-layers.sh` holds the 0/0 ceilings and
core's no-`@fs` rule. The toolhost never
reads or writes `console.db`; the server never runs tools;
the console's person-triggered continuation calls the socket launcher's `continue_session`
(`--resume`).

The HTTP contract is the historical Rust console's (`crates/console/src/lib.rs`, `api.rs`,
`assets.rs`, `auth.rs`; the Rust console was removed with the MoonBit port). The rules below were
checked against a real `target/debug/limes-console` over loopback at the time of the port, and the
golden contract harness in `console/tests/` is the ongoing parity gate.

## Public API

```moonbit
pub async fn build_app_with_config(config : @core.Config, launcher : @launcher.Launcher) -> @moonback.App
pub fn launcher_settings_from(config : @core.Config) -> @launcher.LauncherSettings
pub async fn build_app(token : String, ui_dist : String) -> @moonback.App   // Phase 0 shim
pub async fn listen(host : String, port : UInt16) -> @http.Server
pub let max_body_bytes : Int32 = 65536
```

`build_app_with_config` is the production constructor: `console/src/main.mbt` parses
`@core.Config::from_env()`, builds the launcher with
`@launcher.launcher_from_config(@server.launcher_settings_from(config), config.home)` (which
performs the Kubernetes `kubectl` startup check), and passes both in. `build_app` is the
temporary Phase 0 shim used while `console/src` was still token-only: it reads the rest of the
configuration from the environment and keeps `POST /api/echo` for the old smoke test; the
production app does **not** expose `/api/echo`.

`launcher_settings_from` maps `@core.LauncherSettings` onto `@launcher.LauncherSettings`
field by field: `NoLauncher` → `Disabled`, `profile`, `command`, `image`,
`provider_key_file`, `namespace` → `kube_namespace`, `key_secret`, `image_pull_policy`,
`api_base`, `api_style`, `cpu_*`, `memory_*`, `skills_config_map`, `mcp_config_map`,
`state_pvc`, `audit_pvc`, `human_pvc`, `user`, `selinux`, `pull`.

## Authentication and owner attribution

The console is single-person. Every `/api/*` request except the public `/api/health` probe
must carry the one shared bearer token (`LIMES_CONSOLE_TOKEN`); `LIMES_PERSON_LABEL` (default
`person`; `LIMES_CONSOLE_TOKEN_USER` removed) labels the holder on owner fields and audit
rows. Registries and secrets are person-managed through the authenticated routes; the model
has no write path to them. There are no other
authentication modes, no administrator role, and no administrator-only endpoints:
`GET /api/retention` and `POST /api/retention/prune` are available to the token holder.

Owner fields (launch records, session list and detail) and the owner file are attribution, not
access control. Every session under the console's home and every launch-only record is visible
to the token holder, including ownerless sessions started by the CLI; write endpoints keep
their existing launcher and session rules. `LIMES_MAX_SESSIONS_PER_OWNER` and
`LIMES_MAX_SPEND_USD_PER_OWNER` count only sessions and ledger lines attributed to the token
holder's user name. A create naming an existing launch record, a session `meta.json` or an
owner file is a 409; the same 409 is returned whatever the recorded owner or absence of one.

## One dispatcher, not MoonBack's router

MoonBack's router normalizes repeated and trailing slashes and has no per-route `Allow`; axum
(matchit) matches paths exactly and answers 405 with an `Allow` header. To match the oracle, the
app registers one app-level middleware that:

1. matches the **raw** `req.path` exactly (see `routes.mbt`): `/api/health`, `/api/sessions`,
   `/api/sessions/{id}`, `/api/sessions/{id}/{events,journal,messages,stop}` (the journal route is
   `GET` only, so its `Allow` is `GET`), the session-file routes
   (`/api/uploads`, `/api/uploads/{id}`, `/api/uploads/{id}/content`, `sessions/{id}/sources*`,
   `sessions/{id}/human-files`, `sessions/{id}/workspace*`, `sessions/{id}/diff`,
   `sessions/{id}/artifacts*`, `sessions/{id}/export/patch`, `sessions/{id}/push`),
   `/api/projects`, `/api/projects/{id}`, `/api/host`, `/api/retention`, `/api/retention/prune`,
   `/api/outbox` (`GET,HEAD`), `/api/outbox/reconcile` (`POST`);
   everything else is the static catch-all `/{*path}` (GET/HEAD only);
2. authenticates `/api/*` **before** method matching and before 404, using
   `@core.authenticate_request` on the raw path (`/api/health` and every path outside `/api/`
   are public; `/api/health/`, `/api`, `/api%2fnope` follow the oracle's exact rules). A
   wrong-method request that also fails auth is a 401 carrying the route's `Allow` header, as
   axum's MethodRouter does;
3. answers 405 (empty body + `Allow` in axum order: `GET`, `GET,HEAD`, `GET,HEAD,POST`,
   `GET,HEAD,DELETE`, `POST`) for a known route with a wrong method, and 405 `GET,HEAD` for any
   non-GET/HEAD request that falls to the static catch-all;
4. percent-decodes `{id}` after matching (invalid UTF-8 is the plain 400 `Invalid URL: Invalid
   UTF-8 in \`id\``), then dispatches to the handlers or the static server.

Token authentication, owner attribution, quotas, audit, retention and the JSON shapes live
in `api_util.mbt` / `handlers.mbt` and call `console/core`, `console/session` and
`console/launcher`; this package owns no rule of its own beyond HTTP framing and the route
table.

## Routes

| method(s) | path | behaviour |
|---|---|---|
| GET, HEAD | `/api/health` | public `{"ok":true}` |
| GET, HEAD | `/api/host` | authenticated capability report for the browser's file controls: `{"files": <bool>, "host_bridge": {"url":"http://127.0.0.1:<port>","token":"<64hex>"} \| null}`. `files` is true only when the launcher shares the state root with sessions; `host_bridge` is non-null only when a local host entry passed both `LIMES_HOST_BRIDGE_URL` and `LIMES_HOST_BRIDGE_TOKEN` (ADR 0034), and stays `null` on K8s, remote consoles or with no bridge env. The bridge pair is never in `/api/health`, errors, logs, audit or any other route |
| GET | `/api/sessions` | all sessions + launch-only rows, newest first |
| POST | `/api/sessions` | start via launcher; optional `sources` (uploads or one `{kind:"git",url,ref?}`) or `project_id` (one source mode; repo/project need `allow_shell` + files); optional `provider` (enabled provider name written as the session override before launch; unknown 404, disabled 409, blank 400; rolled back on failed start; audits `provider_update` with the session id); 201 handle; 501 when no launcher; 400/413/403/409/500 |
| GET | `/api/sessions/{id}` | meta + summary + owner/backend/capabilities + subtasks (+ endpoint/diagnostics) |
| DELETE | `/api/sessions/{id}` | stop a console-launched session; 501 when no launcher; 409 for a session this console did not launch |
| GET | `/api/sessions/{id}/events?since=N` | merged timeline, absolute `seq`, 400 on bad `since` |
| GET | `/api/sessions/{id}/journal` | read-only durable facts (ADR 0037): GET only (other verbs incl. `HEAD` → 405 `Allow: GET`); auth 401 before 404/405; malformed/traversal id 400; unknown session 404 identical to `/events`; launch-only record 200 `{available:false}`; body `{session, available, events, summary, checkpoint, warnings}` — newest 200 valid journal events (`events_truncated` when bounded), summary/checkpoint over the whole journal, chain state, `unknown` starts, waits/task counts, checkpoint `verified`/`stale`/`missing`/`invalid` (lagging = verified + `events_after_checkpoint`; ahead = stale), warnings; writes nothing, records no audit row, returns no token, no model route/advice |
| GET, POST | `/api/projects` | list `{projects:[…]}` newest first; create `{name, repo_url, ref?, instructions?}` → 201 `{project}`; create audited `project_create` |
| GET, PUT, DELETE | `/api/projects/{id}` | get `{project}`; full-replace → 200 `{project}`; delete → 204; unknown id 404 `no project with id "<id>"`; update/delete audited `project_update`/`project_delete` (204/404) |
| GET, HEAD | `/api/sessions/{id}/export/patch` | `workspace.diff` as `limes-<id>.patch` (`text/plain; charset=utf-8`, attachment, `nosniff`); 404 only before the host has written the diff (`no diff has been written for session "<id>" yet`), **200 with an empty body** (empty attachment) for a finished no-change session; 413 over the diff read bound; unaudited |
| POST | `/api/sessions/{id}/push` | person action `{branch?}` → 200 `{session, branch, commit, pushed:true}`; 400 bad body/branch; 409 no Git source/running/missing work copy/no changes (no remote branch created)/remote failure (redacted); audits `git_push` true/false |
| POST | `/api/sessions/{id}/messages` | validate one-line text, append to the human inbox, audit |
| GET | `/api/sessions/{id}/human-files` | list attached human files `{session, files:[{id,name,path,bytes,sha256,created_at}]}` (`path` = `/human/files/<name>`), insertion order, unaudited; no running requirement (files persist) |
| POST | `/api/sessions/{id}/human-files` | `{upload_id}` → attach to a running session (`201 {file}`); 400 bad body/upload/path or files off, 404 scope, 409 not running or name/count conflict, 413 over-limit, 501 K8s human channel unreachable; audits `human_file` (ok true/false after the attempt; not audited for malformed body/files-off/scope/K8s-claim refusals) |
| POST | `/api/sessions/{id}/stop` | socket launcher: Engine API `kill?signal=SIGUSR1` to the agent container (200, 409 when it is not running or the record is missing); legacy local: `@session.Session::request_stop` (`host.pid`); 501 for k8s; audited as `ACTION_STOP` |
| GET, HEAD | `/api/audit` | schema-v6 audit read API (ADR 0036): newest-first `{"events":[{seq,ts,user,action,session,ok,detail:{...}}],"next_before":N\|null}`; `limit` default 100/max 500 (400 invalid), exclusive `before=SEQ` cursor; detail is the recorded target JSON object (`{}` for legacy/session rows); never a secret value |
| GET, HEAD | `/api/outbox` | ADR 0037 Phase 4a/4b derived-projection outbox facts (schema v7; two actions: `refresh_mcp_catalogs` → `mcp/catalogs`, `sync_tool_active` → `tools/active`): newest-first `{"summary":{pending,failed,done},"status":"...","limit":N,"rows":[{id,created_at,fact_kind,fact_id,action,target,attempts,status,last_error,detail:{...}}]}`; `status` default `open`, allowed `open`/`pending`/`failed`/`done`/`all` (400 invalid); `limit` default 50/max 200 (400 invalid); `summary` always covers every status; `detail` is parsed tolerantly (empty/malformed → `{}`); reads only, records no audit row, no model route; exact path, `Allow: GET,HEAD` |
| POST | `/api/outbox/reconcile` | strictly person-triggered reconciler (ADR 0037 Phase 4a/4b): lists open rows oldest-first, groups by action (the handler key; `target`/`fact_kind` are not part of it), runs each group's handler at most once per batch in first-appearance action order (rows within a group are id order) — `refresh_mcp_catalogs` materializes the derived MCP catalogs, `sync_tool_active` loads DB active tools and syncs the derived active dirs under the shared process-local `tool_active_lock` — marks only that group's ids done/failed (unknown actions fail with the factual `no reconciler handler for outbox action "<action>"` and remain failed for later passes; no head-of-line guarantee for manually seeded unknown rows); `limit` default 20/max 100 (400 invalid); returns 200 facts `{"processed":N,"done":N,"failed":N,"summary":{...},"results":[{id,action,fact_kind,fact_id,status,last_error}]}` even when rows failed; only **outbox-table** read/mark/summary errors are 500, while an effective-control/registry load failure, active-tool load/sync failure, catalog write failure or unknown action is a failed fact with 200; idempotent for the produced actions (a clean second pass returns `processed:0`); no request body required and any body ignored; changes no DB facts, records no audit row, adds no model route/prompt, starts/stops no toolhost, retries no task/tool/LLM/session call; `Allow: POST` |
| GET, HEAD | `/api/tool-proposals` | Phase 1 tool sedimentation: all DB tools newest first `{"tools":[view...]}` |
| GET, HEAD | `/api/tool-proposals/{id}` | one DB tool `{"tool":view}`; unknown id 404 |
| POST | `/api/tool-proposals/{id}/grant` | body `{scope?:"session"\|"shared"}` (empty/`{}` = session); pending only; 200 `{"tool":view}`; 400 bad body/scope, 404 unknown, 409 not pending, 500 candidate read/verify or materialize failure (before DB: rollback to pending, no active dir; candidate/file state only), 500 DB activation failure with **DB-derived active-dir rollback** (pending orphan removed, other active tools preserved, no blind remove-by-name); reads/validates the candidate through durable (`read_tool_candidate_artifact`), and pending check → candidate read → pre-materialize → DB activation → active-dir sync + marks run in one `grant_tool_locked` critical section under `tool_active_lock` (acquired before the pending check; a concurrent second grant gets 409 and the winner keeps a consistent active dir/rows), then after the committed activation syncs the derived active dirs (`refresh_tool_active_dirs`; sync failure warns and leaves a failed `sync_tool_active` fact, never a 500) before ensure-toolhost/events/catalog refresh; appends `tool_granted`/`tool_activated` control events |
| POST | `/api/tool-proposals/{id}/reject` | optional `{reason?}`; pending only → 200 `{"tool":view}`; 404/409; appends `tool_rejected` |
| POST | `/api/tool-proposals/{id}/revoke` | `{}`/empty; active only; status check + DB-first `repo.revoke_tool` commit (tool/grant revoked + two outbox rows) + active-dir sync + marks run in one `revoke_tool_locked` critical section under `tool_active_lock` (acquired before the status check) → 200 `{"tool":view}`; a DB failure (e.g. not active) leaves the active dir untouched and returns 500 (404/409 as elsewhere); after commit `refresh_tool_active_dirs` syncs/removes the active dir (sync failure warns, keeps the DB revoked, still removes the tool from the catalog when its refresh succeeds, leaves a failed `sync_tool_active` row retried at startup/reconcile, and a sync failure never becomes a post-commit 500 — a later control-event/DB-read failure after commit can still be 500; a persistently failing removal can leave a stale dir a hot-reloading toolhost may still serve until a boundary/reconcile succeeds, and also makes startup sync fail); appends `tool_revoked` |
| POST | `/mcp` | model-facing control MCP (ADR 0033), exact path, not `/api/*`: internal bearer `LIMES_MCP_INTERNAL_TOKEN` + `x-limes-session-id`; JSON-RPC `tools/call` `tool.propose`; success JSON-RPC result text JSON `{candidate,auto_activated,message}`; `-32600` invalid request shape, `-32601` unknown method (`initialize`/`tools/list` included), `-32602` unknown tool/missing or bad params/`manifest_path`, `-32000` validation/policy/quota/path/digest (with `tool_propose_denied`, no rows); proposals disabled → 200 JSON-RPC `-32000`; missing/wrong auth 401 `WWW-Authenticate: Bearer`; missing/invalid session header 400 JSON, nonexistent session 403 JSON; non-POST 405 `Allow: POST` |
| GET, POST | `/api/providers` | person provider registry: list `{providers, default}`; create (201 `{provider}`, duplicate 409); inline `credential:{label?,value}` or `credential_ref` (both 400, unknown ref 400; an inline secret also audits `secret_set`); `is_default`/`enabled`/`make_default`; first enabled provider auto-defaults; audit rows carry `detail:{"name":...}`; an inline credential failure audits `secret_set` false and `provider_create` false; views include `credential_health` (`ok`/`missing`/`symlink`/`not-regular`/`invalid-id`/`no-dir`/`none`); audits `provider_create` |
| PUT, DELETE | `/api/providers/{name}` | partial update (omitted fields, including `base_url`, keep; credential omitted keeps, null clears, value rotates and audits `secret_set`); disabling clears overrides naming the provider; delete 204 (default reassigned; overrides cascade); unknown 404; audits `provider_update`/`delete` |
| POST | `/api/providers/{name}/default` | set the default provider → 200 `{default}`; unknown 404, disabled 409; audits `provider_update` with `detail:{"name","source":"default"}` (distinguishing it from a manual `PUT`) |
| GET, PUT | `/api/sessions/{id}/provider` | read the current per-session override `{session, provider: name\|null}` → 200 (a disabled/vanished provider reports `null`); set/clear with PUT `{provider: name\|null}` → 200; unknown provider 404, disabled 409; PUT audits `provider_update` with the session id and `detail:{"provider":"<name>"\|null}`. The override is policy keyed by the session id; no session-directory check is made |
| GET, POST | `/api/mcp-servers` | list `{servers}`; create (201 `{server}`; duplicate 409; reserved `limes_control`/`limes_tool_*`, invalid URL/tools/artifact 400; an `artifact.name` already used by another enabled server 409); `tools` may be `[]`; optional `artifact`, allowlist `sessions`, inline credential or `credential_ref` (inline also audits `secret_set`; an inline failure audits `secret_set` false and `mcp_server_create` false); no network probe; audits `mcp_server_create` |
| PUT, DELETE | `/api/mcp-servers/{name}` | update (omitted keeps; `artifact`/credential null clears; `sessions` null or `[]` = all; `tools: []` clears; duplicate `artifact.name` across enabled servers 409; a failed allowlist write restores the prior row); delete 204; unknown 404; audits `mcp_server_update` (detail `{name,source:"api"}`, including an inline credential failure) / `delete` (`{name}`); views include `credential_health` |
| POST | `/api/mcp-servers/{name}/discover` | person-triggered MCP discovery: reads the saved URL/auth/credential, runs `initialize` (protocol-version fallback) → `notifications/initialized` → `tools/list` (JSON or SSE, follows `nextCursor`), validates and **saves** the tools → 200 `{server, discovered}`; bounds 10 s/request, 4 MiB/response, 20 pages, 256 tools; unknown server 404, missing credential 400, upstream/protocol failure 502, save failure 500; failures leave the row untouched; audits `mcp_server_update` (ok true/false; `detail` is `{name,source:"discover",tools:N}` on success or `{name,source:"discover"}` when it failed before listing, including unknown-server 404/DB-read 500; manual edits use `source:"api"`); concurrent URL/auth/credential changes 409; the credential is never returned or logged |
| GET, POST | `/api/secrets` | list metadata + fingerprint only `{secrets}`; each row adds `available` (value file usable) and `problem` (`""` or `missing`/`symlink`/`not-regular`/`invalid-id`/`no-dir`); create `{kind,label,value}` → 201 `{secret}` (value never returned); audits `secret_set` with `detail:{"id","kind","label"}` (never the value); an inline credential on a provider/MCP create/update also audits `secret_set` |
| DELETE | `/api/secrets/{id}` | delete 204; unknown/invalid id 404; referenced by a provider/MCP server 409; audits `secret_delete` (ok/false) with `detail:{"id","kind","label"}` for known secrets and `{"id"}` for unknown/invalid ids |
| GET | `/api/skills` | list `{skills}` (name, description, source, source_url, source_ref, commit, manifest_sha256, enabled, timestamps) |
| POST | `/api/skills/import` | `{url, ref?, name?}` (`name` selects one skill by frontmatter name) → 201 `{imported, skills}`; clone/validation/limit failures answer 400 with the sentence; every target (enabled or `.disabled-*`) is preflighted before any existing skill is replaced; placement backs up existing directories and rows and rolls back every earlier skill if a later placement/DB write fails; a re-import replaces/re-enables the same name; audits `skill_import` `{skills,commit}` / `{source_url}` |
| PUT | `/api/skills/{name}` | `{enabled: true\|false}` → 200 `{skill}`; moves bytes between `<home>/skills/<name>` and hidden `.disabled-<name>` (host scan skips dot directories), updates `enabled` and rolls the rename back if the DB update fails; missing/invalid body 400, unknown 404, missing/inconsistent directory 500; already-in-state is idempotent; audits `skill_update` with `detail:{"name","enabled"}` |
| DELETE | `/api/skills/{name}` | remove the skill's directory(ies) and DB row → 204; unknown 404; directories are staged hidden (`.deleting-*`), the row is deleted, and the directories are restored if the DB delete fails; staged bytes are removed after success (a failure there warns, the hidden dir is not delivered); audits `skill_delete` |
| GET | `/api/toolhost` | managed local toolhost or external override `{mode,url,image,status,detail,updated_at}`; refreshes/persists live state |
| POST | `/api/toolhost/start\|stop\|restart` | same object (200 even for a soft `failed`/`unsupported` with `detail`); audits `toolhost_start`/`stop`/`restart` |
| GET | `/api/retention` | retention report (any token holder; `console/durable` `candidates`/`cutoff_for`/`EPHEMERAL_DIR`) |
| POST | `/api/retention/prune` | sweep of `ephemeral/` only (any token holder; `console/durable` `prune`/`log_report`) |
| GET, HEAD | `/`, `/{*path}` | static UI from `config.ui_dist` with `assets.rs` semantics |

`GET /api/tools` is the artifact view over DB `mcp_servers` rows carrying `artifact` metadata;
DB tools are only through `/api/tool-proposals`, and all three proposal POSTs return 200
`{"tool": view}` (no 201/204); `control_events` are separate from the 25 `console_audit`
actions; actors are `session:<sid>` for denied/proposed, `auto` for auto activation/rejection,
and the person label (`LIMES_PERSON_LABEL`) for proposal actions; a grant appends
`tool_granted` + `tool_activated`, reject records the optional reason in `tool_rejected`, and
candidate artifacts are kept on pending/reject/revoke (revoke removes the active directory through
the DB-first derived sync; a persistently failing removal can leave a stale dir until a boundary/reconcile
succeeds). `served` is true only for an active tool when the managed local toolhost is running
or an external `LIMES_TOOLHOST_URL` is set; otherwise active tools are `served:false`,
absent from catalogs, and their lease is 403. A control lease with proposals off/self URL
unset is 403 with the disabled/not-configured message. Proposal names are not reserved-checked;
person-created `mcp_servers` rows reject `limes_control`/`limes_tool_*` at the API. The console
UI's **Proposals** view calls the same list/detail/grant/reject/revoke routes; the ADR 0035
**MCP / Skills / Providers / Toolhost** views call the registry routes above. `/mcp` is the
only non-`/api` authenticated route besides `/internal/*`: it uses the internal MCP token and
session header, never the person bearer token, and is authenticated before method checks.

The session-file routes (uploads, sources, human files, workspace, diff, artifacts,
`/export/patch`, `/push`, `/api/host`) keep auth-before-404/405 and their full status contract
is in [console/README.md](../README.md#session-files-uploads-sources-artifacts) and
[docs/local-first.md](../../docs/local-first.md#files-and-outputs). `GET /api/host` keeps the
`files` capability and adds `host_bridge`: `null` on K8s, remote consoles and any console
without bridge env, or `{"url":"http://127.0.0.1:<port>","token":"<64hex>"}` when the local
host entry configured both `LIMES_HOST_BRIDGE_URL` and `LIMES_HOST_BRIDGE_TOKEN` (ADR 0034).
The bridge is local-only; the server never calls it, and the pair is exposed only by this
authenticated route (never in `/api/health`, errors, logs, audit or another route). P1a's artifact list
snapshots `outputs/` **and** the optional model-declared `outputs/artifacts.json`
(`from: "declared"`); human-file bytes are on the human channel (`0755` dirs/`0644` files so
a different-uid agent can read them; the mount is read-only; not secret) and their rows in
`console.db`; the server itself writes neither files nor launch/file-fact rows (its DB writes
are project rows for `/api/projects`, tool rows for `/mcp`/`/api/tool-proposals` and person
registry rows, all through `console/repo` and audited). P1b's
`/api/projects`, `/export/patch` and `/push` routes are in the table above; a Git source
appears in `GET /sources` with `url`/`ref?`/`commit` and `…/content` is 400 (`… is a git
repository, not a downloadable file`).

There are no stubbed routes. `POST /api/echo` exists only in the `build_app` shim.

### Static UI (`static.mbt`)

The catch-all decodes the path, turns anything under `/api` into a JSON 404, answers a missing
UI root with the one-line note on `/` (200) and a 404 note elsewhere, rejects dot/hidden/empty
segments with the Rust 400 text, canonicalizes the candidate and requires it to remain a regular
file under the root (so a symlink cannot escape), and serves files with
`Content-Type` (the small `assets.rs` MIME table), `X-Content-Type-Options: nosniff`,
`Cache-Control: no-cache` and `Content-Length`. HEAD returns the headers and no body.

## Request bodies

`POST /api/sessions` accepts `task`, optional `session`/`model`/`provider`, and the explicit
capability grants `allow_shell`/`allow_forge` (both default false). The grants are passed
to the launcher and recorded in the child environment; the model cannot change them.
It and `POST /api/sessions/{id}/messages` read the body through
`RequestBody::reader(no_buffer=true)` with a **2 MiB raw bound** (axum's default
`DefaultBodyLimit`), so the JSON envelope around a 64 KiB text/task fits; exceeding it is the
same 400 extractor refusal Rust gives (`Failed to buffer the request body: length limit
exceeded`). The **64 KiB field limits** are then applied to `text` and `task` in UTF-8 bytes
after parsing and answer 413 `text/task must be at most 65536 bytes`; `model` is capped at 512
bytes and `message` validation checks blank/newline before length, as in Rust. Content-Type is
checked first (`application/json` or `application/*+json`) because axum's Json extractor does;
then JSON syntax, then the handler's own validation order (messages validate the body before
checking the session; create checks the no-launcher 501 before reading a body; invalid ids are
rejected before the body).

## Tests

`moon test --target native console/server` — the package tests:

- `adapter_wbtest.mbt`: pure helpers (path safety, MIME table, `since` parsing, route table,
  percent decoding, message formatting) and real-TCP loopback tests for health/HEAD, auth
  before 404 and before 405, `Allow` headers, static files/traversal/symlink escape, missing UI,
  the 64 KiB body limit, and raw invalid-UTF-8 paths. Requests are hand-written HTTP over a
  socket so attacker paths reach the server byte-for-byte (a high-level client normalizes
  `..` and `%2f`).
- `durable_facts_wbtest.mbt`: the `GET /api/sessions/{id}/journal` route and facts
  (ADR 0037): exact route match with `Allow: GET` and 405 for POST/PUT/DELETE/PATCH/HEAD,
  auth 401 before 405/404, 400 traversal/malformed ids, the same 404 as `/events`, 200 for
  verified and stale checkpoints / unknown operation / torn journal, the six-key JSON shape,
  raw event number spelling, launch-only `available:false`, no token/audit row/file writes,
  trailing-slash and sibling 404, and no recommendation wording. `console/durable`'s **42**
  tests live beside it (13 journal model, retention 6, usage-ledger 3, MCP-catalog 3, secret
  store 6 — 2 read/health + 4 write/delete moved in wave 5 — and tool artifact store 11: 6 moved
  in wave 5 plus 5 wave-6 candidate-read/symlink/sync/last-good/manifest-name-mismatch tests). The composition's installed audit/catalog/secret ports and the `@durable`
  retention and spend-quota composition are exercised by the existing audit, catalog, registry,
  retention and quota tests; the server still writes no files.
- `outbox_wbtest.mbt` (ADR 0037 Phase 4a/4b; 13 tests): exact route matching with `Allow:
  GET,HEAD` for `/api/outbox` and `Allow: POST` for `/api/outbox/reconcile`, auth 401 before
  404/405, `GET` default `open`/filters/limits/400s and the all-status summary, tolerant `detail`
  parsing, an enqueued row forcing an explicit-boundary catalog write (including repairing a
  deleted/stale catalog with an unchanged signature), a forced materialization failure marking
  rows failed and a later reconcile repairing them, bounded/idempotent reconcile batches, the
  unknown-action error text, and unchanged DB facts (MCP rows, allowlists, tools, toolhost,
  audit) with no audit row; a **restart test** (`a startup explicit boundary resolves failed
  catalog rows once the blocker is gone`) runs a failed startup with a blocking `<home>/mcp`
  file, removes the blocker, starts a new process and asserts the startup explicit boundary
  resolves the row (catalog exists, row done, `attempts` 1→2) without calling reconcile. Wave 6
  adds: activation and revoke explicit boundaries syncing active dirs and marking both rows done;
  a forced active-dir sync failure after the DB commit leaving a failed fact that reconcile
  repairs; a startup explicit boundary resolving a failed `sync_tool_active` row; startup sync
  removing an orphan active entry with the baseline unchanged; startup sync recreating a missing
  active dir for an active DB tool; and reconcile handling both projection actions in one bounded
  batch in id order. `tool_control_wbtest.mbt` (9 tests; +3) pins operator grant reading and
  verifying the candidate through durable; **concurrent double grant** serializing to one 200,
  one 409 (`is not pending`), one event pair, one consistent active dir and no open/failed row
  from the loser; and a **failed grant** rolling back through DB-derived sync, repairing another
  active tool's removed dir, removing a stale/orphan entry and the pending tool's orphan without
  blind name removal. Server package total is **104** (was 95; wave 6 +9:
  outbox 7→13 and tool_control 6→9).
- `api_wbtest.mbt`: sessions list/detail/events/messages/stop with a fixture home; one
  token seeing every session and launch-only record (owner fields exposed, ownerless CLI
  sessions included, malformed ids 400, missing ids 404); create/quota/delete/message/audit
  and 409 conflict rules through a local launcher with a fake `podman` script; Kubernetes
  human-claim message rules; spend quota 403 with owner-attributed ledger lines; failed-start
  audit. Socket-launcher soft stop is covered with an injected Engine API exchange (200 +
  `kill?signal=SIGUSR1` request, 409 for a gone container, 409 for a missing launch record,
  audit rows) and `stop_command` capabilities (true for a running socket session with a local
  directory, false for k8s). A compatibility script for the fake runtime lives in
  `install_fake_podman`. P1a coverage in `files_wbtest.mbt` adds the `/human-files` GET/POST
  contract (auth/405/exact path, body validation, files-off 400, scope 404, K8s human-claim
  501, not-running/conflict 409, too-large 413, 201 shape/list order, `human_file` audit rule)
  and the declared-artifact list path. P1b coverage adds `/api/projects` CRUD (validation,
  `Allow`, 404, audit rows), create from `{kind:"git",...}`/`project_id` (one mode, unknown
  project, URL/ref validation, grant/capability refusal, clone rollback, `project_id` in the
  launch record), `GET/HEAD /export/patch` (404 pre-write vs 200 empty for a finished
  no-change session; `/diff` empty there too), `/push` (400/409/success/audit; no-change
  creates no remote branch), the Git source
  entry/content-400 and the audit actions. Phase 1 tool sedimentation coverage
  (`tools_wbtest.mbt` and additions) covers `/mcp` (auth/405, session header, `tool.propose`
  replies and errors, proposals disabled), the proposal API (GET/HEAD list/detail, POST
  grant/reject/revoke statuses and `control_events`, no `console_audit` rows), catalog merge,
  per-session catalogs, reserved names and `served`. ADR 0035 coverage (`registries` tests)
  covers the provider/MCP server/secret/skill/toolhost routes: validation and reserved names,
  inline credential vs `credential_ref` (and mutual exclusion/unknown ref), write-only secret
  responses and 409-on-referenced delete, allowlists, skill import errors, toolhost soft
  statuses, and the new audit rows.

Cross-checks: the in-repo black-box harness (`console/tests/run.sh --golden`, maintained by
contract-tests) is the authoritative parity run; its cases compare exact statuses, JSON (with
only the serde rejection detail normalised) and files, and no longer include a multi-user
group.

## Known gaps / intentional differences

- **Rejection prose.** Error shapes, statuses and the deterministic handler prefixes match
  Rust, but the parenthesised serde/JSON-parser detail (line/column, "invalid type: integer
  `123`") comes from MoonBit's JSON parser and differs from serde's wording. The black-box
  contract harness normalises only that parenthesised detail (`<REJECTION_DETAIL>`) and keeps
  the prefix, status and `{"error": ...}` shape strict.
- **Launcher additions.** The 201 body is emitted as Rust's `{session, backend, containers}`;
  the launcher's additive `runtime` is stripped there. The launch record stored by
  `console/launcher` in `console.db` (`launches.record_json`) still carries `runtime`
  (launcher-owned; not this package); legacy `launches.jsonl` is import-only and renamed
  `launches.jsonl.imported` after the one-time import.
- **Single-token authentication.** `@core.authenticate_request` implements the shared
  bearer token only; the server tests exercise the token path and core's tests cover the
  token rules.
- **Soft-stop delivery** is the backend's contract: the socket launcher's Engine API
  `kill?signal=SIGUSR1` request is unit-tested with a fake exchange, and legacy local
  SIGUSR1 delivery is the session package's contract. The server tests cover the 200/409/501
  handler wiring and the audit rows.
- **Outbox/reconciler covers two projections (Phase 4a/4b), not the whole phase.** The outbox and
  reconciler cover derived MCP catalogs (`refresh_mcp_catalogs`) and tool active dirs
  (`sync_tool_active`): the four MCP/toolhost mutations enqueue one refresh row, while
  `activate_tool`/`revoke_tool` enqueue two rows in one transaction (refresh first, then sync; a
  failed insert rolls the fact and both rows back); upserts/allowlist re-sets/toolhost saves enqueue
  conservatively even when values are unchanged; missing deletes/rolled-back transactions enqueue
  nothing; a failed request can leave a pending row from an intermediate write, resolved at the
  next boundary. Other cross-store projections (file seeds/uploads/workspaces/snapshot blobs,
  human files, Git seeds, skills bytes/enable state) still use
  explicit-boundary materialization plus rollback-on-known-error without outbox rows. The old
  "tool revoke removes the active directory before the DB revoke" gap is replaced by DB-first
  revoke + visible pending repair: a persistently failing active-dir removal can leave a stale dir
  a hot-reloading toolhost may still serve until a boundary/reconcile succeeds (catalog no longer
  advertises it; failed fact visible); if the catalog refresh also fails the old catalog stays; the
  pre-existing toolhost start/stop-before-row gap remains and is not covered by the outbox.
  Concurrency: active-dir mutations/syncs serialize on the package-level process-local
  `tool_active_lock` (grant/auto/revoke/reconcile/startup; lock acquired before the status check;
  concurrent second grant → one 200, one 409; stale DB snapshot cannot re-materialize a revoked
  tool or mark newer rows done; failed activation rolls back from the DB active set, not blind
  remove-by-name); one console process per home, no cross-process lock. A candidate manifest
  `name` must equal the desired active name (per-tool error, last-good preserved). Residuals:
  last-good active bytes can still be served while a candidate read fails; `lstat` non-not-found
  errors are treated as `Unknown`/absent (EACCES/EIO edge; a sync could mark done with inaccessible
  remnants); a failed startup sync does not block the lazy rule; candidate read is lstat-then-read
  (TOCTOU); the toolhost scans hidden/symlinked entries (pre-existing). There
  is no outbox pruning/retention, no UI panel for
  outbox/reconciler (API, startup explicit boundaries + warning only), and no background loop or automatic reconciler:
  the reconciler runs only on `POST /api/outbox/reconcile`; startup explicit boundaries sync the
  active dirs (before the existing lazy toolhost rule) and materialize the catalogs, and may
  resolve open rows for both actions, then report remaining unresolved rows as a warning. Unknown
  actions cannot currently be produced by this
  console (DB tests cover arbitrary rows; this package's tests cover the message); an unknown
  action is marked failed and remains failed for later passes, with no head-of-line guarantee for
  manually seeded rows. The handler key is the action only (`target`/`fact_kind` are not part of
  it). Outbox row transitions are facts and never change grants/enablement/policy/sessions/
  toolhost state or retry a task/tool/LLM/session call; `last_error` is bounded factual text
  (≤1000 code units; may name the failed catalog/active/candidate path, visible only through the person token and
  the console log) and never holds a secret/credential/value/argv. No outbox row or `last_error`
  is exposed through a model route, prompt, tool, capability or catalog; the outbox API is
  person-token only and adds no new mount (locally the agent gets `<home>` read-only at `/state`;
  `console.db` is `0600` there, so readability follows the existing uid/permissions and mount
  boundary, ADR 0032). A partial global/session catalog write is possible (both are attempted and
  errors joined); catalogs are non-authoritative and the signature/rows stay failed until the next
  explicit boundary or reconcile repairs them; active-dir sync is per-tool fault-tolerant and
  preserves the last-good dir.
- **P1a/P1b/P1-tools scope.** Human files, the `outputs/artifacts.json` manifest, Projects, Git
  sources, patch export and push are not in the 43-case golden harness (they are covered by
  package/UI tests and the container smoke; `project_id` is omitted when absent so existing
  transcripts stay identical). Phase 1 tool sedimentation (`/mcp`, `/api/tool-proposals`,
  per-session catalogs, toolhost directory mode) is also not in the golden harness; the
  golden 43 stays for existing transcripts. Human-file attach requires a running session and
  writes no auto message; there is no delete/rename/overwrite route. `record_artifact` is a
  model-written manifest, not an MCP tool or a server route. Git token resolution/clone/push
  live in `console/launcher/git.mbt`; the server never handles the token or runs git.
  `/api/projects`, the tool routes and the ADR 0035 registry routes are the server's DB
  writes; it writes no files (tool artifacts and secret bytes are written by
  `console/durable/{tools,secrets}.mbt`, skill bytes by `console/launcher/skills.mbt`). The toolhost never reads the DB. No SSH,
  PR/`gh`, force push, zip bundle or live project checkout in P1b; no auto-deopt/executor
  routing/workspace tools or partial capability narrowing in Phase 1 tools. The person
  **Proposals** UI (v0.19.1) is a client of the existing `/api/tool-proposals` routes; the
  server has no UI-specific endpoint or templating. ADR 0035 person registries **are** covered
  by package tests, but registry mutations are not in the 43-case golden harness; K8s
  toolhost/skill delivery is out of scope this iteration, and the server never starts a
  container directly (the launcher owns the managed toolhost).
