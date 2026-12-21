# console/server — the MoonBack adapter

The only package in the rewritten console that imports MoonBack. Every other console package
(`console/core`, `console/session`, `console/launcher`, `console/db`) is HTTP-free, so the
web framework is isolated to this boundary and could be replaced without touching the control
plane's rules. The server writes **no files** and no launch/file-fact/human-file rows: those
are written by `console/launcher`/`console/core` through `console/db`; it reads the launch/
audit state back through the launcher (and uses `@db.control_db_path` to name
`<home>/console.db` in the stop-404 error). Its **one DB write** is P1b project CRUD:
`projects.mbt` inserts/updates/deletes project rows through `console/db` for `/api/projects`
(audited through `console/core`); every other route only reads.

The HTTP contract is the Rust console's (`crates/console/src/lib.rs`, `api.rs`, `assets.rs`,
`auth.rs`). The rules below were checked against a real `target/debug/limes-console` over
loopback, and the golden contract harness in `console/tests/` is the ongoing parity gate.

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

The console is single-operator. Every `/api/*` request except the public `/api/health` probe
must carry the one shared bearer token (`LIMES_CONSOLE_TOKEN`); `LIMES_CONSOLE_TOKEN_USER`
(default `operator`) labels the holder on owner fields and audit rows. There are no other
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
   `/api/sessions/{id}`, `/api/sessions/{id}/{events,messages,stop}`, the session-file routes
   (`/api/uploads`, `/api/uploads/{id}`, `/api/uploads/{id}/content`, `sessions/{id}/sources*`,
   `sessions/{id}/human-files`, `sessions/{id}/workspace*`, `sessions/{id}/diff`,
   `sessions/{id}/artifacts*`, `sessions/{id}/export/patch`, `sessions/{id}/push`),
   `/api/projects`, `/api/projects/{id}`, `/api/host`, `/api/retention`, `/api/retention/prune`;
   everything else is the static catch-all `/{*path}` (GET/HEAD only);
2. authenticates `/api/*` **before** method matching and before 404, using
   `@core.authenticate_request` on the raw path (`/api/health` and every path outside `/api/`
   are public; `/api/health/`, `/api`, `/api%2fnope` follow the oracle's exact rules). A
   wrong-method request that also fails auth is a 401 carrying the route's `Allow` header, as
   axum's MethodRouter does;
3. answers 405 (empty body + `Allow` in axum order: `GET,HEAD`, `GET,HEAD,POST`,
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
| GET | `/api/sessions` | all sessions + launch-only rows, newest first |
| POST | `/api/sessions` | start via launcher; optional `sources` (uploads or one `{kind:"git",url,ref?}`) or `project_id` (one source mode; repo/project need `allow_shell` + files); 201 handle; 501 when no launcher; 400/413/403/409/500 |
| GET | `/api/sessions/{id}` | meta + summary + owner/backend/capabilities + subtasks (+ endpoint/diagnostics) |
| DELETE | `/api/sessions/{id}` | stop a console-launched session; 501 when no launcher; 409 for a session this console did not launch |
| GET | `/api/sessions/{id}/events?since=N` | merged timeline, absolute `seq`, 400 on bad `since` |
| GET, POST | `/api/projects` | list `{projects:[…]}` newest first; create `{name, repo_url, ref?, instructions?}` → 201 `{project}`; create audited `project_create` |
| GET, PUT, DELETE | `/api/projects/{id}` | get `{project}`; full-replace → 200 `{project}`; delete → 204; unknown id 404 `no project with id "<id>"`; update/delete audited `project_update`/`project_delete` (204/404) |
| GET, HEAD | `/api/sessions/{id}/export/patch` | `workspace.diff` as `limes-<id>.patch` (`text/plain; charset=utf-8`, attachment, `nosniff`); 404 only before the host has written the diff (`no diff has been written for session "<id>" yet`), **200 with an empty body** (empty attachment) for a finished no-change session; 413 over the diff read bound; unaudited |
| POST | `/api/sessions/{id}/push` | person action `{branch?}` → 200 `{session, branch, commit, pushed:true}`; 400 bad body/branch; 409 no Git source/running/missing work copy/no changes (no remote branch created)/remote failure (redacted); audits `git_push` true/false |
| POST | `/api/sessions/{id}/messages` | validate one-line text, append to the human inbox, audit |
| GET | `/api/sessions/{id}/human-files` | list attached human files `{session, files:[{id,name,path,bytes,sha256,created_at}]}` (`path` = `/human/files/<name>`), insertion order, unaudited; no running requirement (files persist) |
| POST | `/api/sessions/{id}/human-files` | `{upload_id}` → attach to a running session (`201 {file}`); 400 bad body/upload/path or files off, 404 scope, 409 not running or name/count conflict, 413 over-limit, 501 K8s human channel unreachable; audits `human_file` (ok true/false after the attempt; not audited for malformed body/files-off/scope/K8s-claim refusals) |
| POST | `/api/sessions/{id}/stop` | socket launcher: Engine API `kill?signal=SIGUSR1` to the agent container (200, 409 when it is not running or the record is missing); legacy local: `@session.Session::request_stop` (`host.pid`); 501 for k8s; audited as `ACTION_STOP` |
| GET | `/api/retention` | retention report (any token holder) |
| POST | `/api/retention/prune` | sweep of `ephemeral/` only (any token holder) |
| GET, HEAD | `/`, `/{*path}` | static UI from `config.ui_dist` with `assets.rs` semantics |

The session-file routes (uploads, sources, human files, workspace, diff, artifacts,
`/export/patch`, `/push`, `/api/host`) keep auth-before-404/405 and their full status contract
is in [console/README.md](../README.md#session-files-uploads-sources-artifacts) and
[docs/local-first.md](../../docs/local-first.md#files-and-outputs). P1a's artifact list
snapshots `outputs/` **and** the optional model-declared `outputs/artifacts.json`
(`from: "declared"`); human-file bytes are on the human channel (`0755` dirs/`0644` files so
a different-uid agent can read them; the mount is read-only; not secret) and their rows in
`console.db`; the server itself writes neither files nor launch/file-fact rows (its only DB
write is project rows for `/api/projects` through `console/db`, audited). P1b's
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

`POST /api/sessions` accepts `task`, optional `session`/`model`, and the explicit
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

`moon test --target native console/server` — 23 tests:

- `adapter_wbtest.mbt`: pure helpers (path safety, MIME table, `since` parsing, route table,
  percent decoding, message formatting) and real-TCP loopback tests for health/HEAD, auth
  before 404 and before 405, `Allow` headers, static files/traversal/symlink escape, missing UI,
  the 64 KiB body limit, and raw invalid-UTF-8 paths. Requests are hand-written HTTP over a
  socket so attacker paths reach the server byte-for-byte (a high-level client normalizes
  `..` and `%2f`).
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
  entry/content-400 and the eleven audit actions.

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
- **P1a/P1b scope.** Human files, the `outputs/artifacts.json` manifest, Projects, Git
  sources, patch export and push are not in the 43-case golden harness (they are covered by
  package/UI tests and the container smoke; `project_id` is omitted when absent so existing
  transcripts stay identical). Human-file attach requires a running session and writes no
  auto message; there is no delete/rename/overwrite route. `record_artifact` is a model-written
  manifest, not an MCP tool or a server route. Git token resolution/clone/push live in
  `console/launcher/git.mbt`; the server never handles the token or runs git. `/api/projects`
  is the server's only DB write; it writes no files. No SSH, PR/`gh`, force push, zip bundle or
  live project checkout in P1b.
