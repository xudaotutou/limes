# limes-console (MoonBit)

The Limes control plane, written in MoonBit on
[MoonBack 0.9.0](https://github.com/moonbitlang/moonback) and `moonbitlang/x`. It replaced
the earlier Rust console, which was kept as the behaviour oracle during the port and has
since been removed. The Rust host, `crates/session` and the gateway remain in the tree; the gateway is still its own MoonBit module (now built as two dynamic artifacts — see [gateway/README.md](../gateway/README.md)).

The operator guide is [docs/local-first.md](../docs/local-first.md): build, `limes-console
setup` / `start` / `serve`, every flag, config/key locations, runtime notes, troubleshooting
and limits. The decision record is [ADR 0010](../docs/adr/0010-moonbit-console.md).

## Status

Feature-complete: the API (including the P0/P0.1/P1a/P1b session file surface, Projects, patch
export and person-initiated push, the Phase 1 model-proposed tool control/operator API), the
SQLite WAL control-plane store (Phase 1 + P1a/P1b schema v2/v3 + tool sedimentation v4,
`console.db`), the containerized `setup`/`start`/`down` host bootstrap with the **P2 local
host bridge** (`bridge` command and lifecycle; `/api/host` `host_bridge` capability), the
env-driven `serve` and the golden black-box contract are implemented, and `just console*` /
the console Containerfiles build this module. The console image carries `git` for P1b
repository sources (a console control-plane dependency, never an agent tool). The **P2 host
bridge** is host-side: the console server only validates/redacts `LIMES_HOST_BRIDGE_URL`/
`_TOKEN` and reports `host_bridge` at `GET /api/host`; it never calls the bridge, spawns it or
learns a folder path (see [Local host bridge (P2)](#local-host-bridge-p2)).
The 43-case contract runs against a checked-in golden store: 18 transcripts captured from the
Rust console before it was removed, plus 25 recorded from the MoonBit candidate — the eight
earlier candidate cases (`startup/startup_fail_closed` after the single-operator change, the
three `local_create*` launcher cases after the local usage-ledger/Kiri `--user` change, the
two `tools_*` cases for the tool-artifact metadata, `launcher/local_create_idempotent` for the
control-plane `request_id` intake, and `write/messages_idempotent` for the human-channel
`request_id`) and the 17 re-recorded for the DB-backed store and `console.db` error text
(`read/sessions_launch_only_list`, `write/messages_write`, `write/messages_limits`,
`write/stop_soft`, the five remaining launcher cases and the eight `k8s/*` cases). The manifest
records each case's `recordedFrom` provenance and
`--record-golden` (explicit case selection) records new or intentionally changed cases from the
candidate ([ADR 0024](../docs/adr/0024-candidate-recorded-goldens.md)). Nothing here depends on
that console.

| package | owns | state |
|---|---|---|
| `console/src/` | executable: CLI parsing and help (`cli.mbt`), path/config/UI rules (`paths.mbt`), host `setup`/`start`/`down` bootstrap, banner, listener, signals, env-driven `serve`; **P2 local host bridge** (`bridge.mbt`: loopback HTTP protocol, deterministic walker + skip/secret rules, SHA-256 manifest, native picker, in-memory grants, save plan/atomic write, path/symlink checks, `bridge` command) and bridge start/down lifecycle (mint token, detached child, state file `<home>/host-bridge.json`, health wait, `--detach`, cleanup) | complete |
| `console/server/` | **the only package that imports MoonBack**: adapter, routing, middleware, static files, bounded bodies, JSON responses; session-file handlers (`files.mbt`: upload streaming, sources/workspace/diff/artifacts, P1a `/human-files`, P1b `/export/patch` and `/push`, `/api/host` with `files` + `host_bridge: {"url","token"} | null`) and `projects.mbt` (`/api/projects` CRUD); the model-facing `/mcp` control endpoint (`tool.propose`) and operator `/api/tool-proposals` routes (Phase 1 tool sedimentation) — reads from launcher/`db`, streams bytes into launcher, writes no files; DB writes go through `console/db` and artifact files through `console/launcher/tools.mbt`; never calls the P2 host bridge, never spawns it, never learns a folder path | complete |
| `console/core/` | config (incl. `LIMES_TOOLHOST_URL`, `LIMES_TOOL_AUTO_GLOBAL`, `LIMES_TOOL_PROPOSALS`; P2 `LIMES_HOST_BRIDGE_URL`/`LIMES_HOST_BRIDGE_TOKEN` with both-or-neither/loopback/64-hex validation and redacted Debug), ids, token authentication, console audit (via `console/db`: `console_audit`), quota, retention, MCP registry + effective control/catalog helpers (registry + DB active tools + `limes_control`, per-session catalogs) | complete |
| `console/launcher/` | socket launcher (Engine API over a Unix socket; `kiri`/`docker`/`podman` profiles) + soft stop, legacy host-CLI local profiles, K8s, launch records and file-facts metadata (via `console/db`), labels, probes, image policy, key passing; **session file store** (`files.mbt`: `FileLimits`, path normalization, upload staging, source materialization/rollback, workspace tree/read/preview, diff read, snapshot blobs, artifact snapshot/pin/preview/download, declared-manifest snapshot), **human files** (`human_files.mbt`: attach/list, running-session/conflict/limit checks, staging consumed on success, `0644` human-channel blobs in `0755` dirs readable by the agent), the **manifest reader** (`artifact_manifest.mbt`: `outputs/artifacts.json`), **P1b Git** (`git.mbt`: token resolution/redaction, URL/ref/branch validation, clone, push, project materialization/`project.md`), and **Phase 1 tool artifacts** (`tools.mbt`: manifest/path/digest validation, `permissions_empty`, quotas, candidate store, atomic active materialization/removal) | complete |
| `console/session/` | session reader: meta, transcript, timeline, tasks, exec, human channel, soft stop | complete |
| `console/db/` | **sixth package**: calls SQLite through `moonbit-community/sqlite3@0.2.5` (Apache-2.0; SQLite 3.49.1; native+wasm; transitive `moonbitlang/async`, declared 0.22.7 and resolved 0.22.11), schema v1/v2/v3/v4 + migrations, one-time legacy importer, `launches`/`console_audit`/`file_sessions`/`sources` (incl. Git `url`/`ref`/`commit`)/`human_files`/`artifacts`/`projects` APIs (`artifacts.from` ∈ `outputs`/`pinned`/`declared`, `mode` ∈ `files`/`empty`/`repo`), plus Phase 1 `tools`/`tool_builds`/`capability_grants`/`control_events` APIs (`tools.mbt`); the only package that calls SQLite; statically linked into the console binary | complete |
| `console/tests/` | black-box 43-case contract harness (DB-backed: reads `console.db` for launches/audit; human files, projects, Git and push/patch are not golden cases), fixtures, fake runtimes, golden store | complete (golden mode; `--record-golden` for new/changed cases; oracle modes kept) |

Contract state last measured on 2026-12-21, after the DB-backed re-record:
**43/43 golden harness cases pass**, and `--strict-runtime-protocol` also passes 43/43
(0 advisory runtime-protocol diffs; the 12 earlier advisory baselines were refreshed when the
22 cases affected by `console.db` were re-recorded from the candidate). API, filesystem and
semantic checks are strict; future launcher preflight/tool-env changes remain advisory unless
`--strict-runtime-protocol` is passed. The golden store holds 43 normalised transcripts: 18
captured from the Rust oracle before it was removed and 25 recorded from the MoonBit
candidate (the eight earlier candidate cases plus the 17 oracle-captured cases re-recorded on
2026-12-21 for the DB-backed store and `console.db` error text), with `recordedFrom`
provenance per case in the manifest; the suite runs in candidate-only golden mode. Package
tests at v0.20.0: **436** total (src 89, server 67, core 67, launcher 132, session 41, db 40).
v0.19.3 was 411 (src 72, server 66, core 60, launcher 132, session 41, db 40); P2 adds +17
`console/src` bridge protocol/lifecycle/CLI tests, +7 `console/core` config/redaction tests
and +1 `console/server` `/api/host` test. `just moon-test` runs them (with the rest of the
workspace), or `just console-test` for the console packages only.

## Build and test

All commands go through `just` (`just` is the only build front-end; there is no Makefile):

```sh
just moon-check             # type-check the six-module MoonBit workspace (--deny-warn)
just moon-test              # every MoonBit module: kernel, gateway, UI, console, edge and forge
just console-check          # type-check the console packages only
just console-test           # run the console packages' tests only
just moon-console           # build build/console/limes-console (native); alias: just console
just moon-console-musl      # static Linux binary via scripts/mooncc; alias: just console-musl
just moon-console-smoke     # loopback smoke: fail-closed, port 0, auth, static, body, SIGTERM
just moon-console-golden    # 43-case contract harness against console/tests/golden/
just console-image          # runtime image: static MoonBit console + build/ui + kubectl
```

`just moon-console-smoke` and `just moon-console-golden` are **CI and release gates**; they
are not inside `just check`. `just moon-console-golden` and `console/tests/run.sh --golden`
run the MoonBit binary against the committed transcripts in `console/tests/golden/`.
`console/tests/run.sh` defaults to that golden mode when no oracle binary is present; the
oracle modes (`--oracle-bin`, `--write-golden`, `--oracle-only`) remain for intentional
contract changes when a Rust console binary is supplied externally. See
[console/tests/README.md](tests/README.md). `scripts/check-console-security.sh` (in
`just check`) is the source gate described below.

## Containerized console: `setup`, `start`, `down`, `serve`

The console server always runs in a container in a deployment ([ADR 0030](../docs/adr/0030-containerized-console-and-socket-launcher.md)).
On one host the `limes-console` host bootstrap runs the console container and sessions are
created through the **socket launcher** (Docker-compatible Engine API over a Unix socket);
Windows/Kiri uses [tools/limes-launcher](../tools/limes-launcher/README.md) for the same
shape; Kubernetes runs the same `limes-console:dev` image as a Deployment with
`LIMES_LAUNCHER=k8s`.

- `limes-console setup` probes a local runtime in the order **kiri → docker → podman** (an
  explicit `--runtime` never falls back), resolves the container socket (`--socket` >
  `LIMES_CONSOLE_SOCKET` > Docker `/var/run/docker.sock`; Podman
  `$XDG_RUNTIME_DIR/podman/podman.sock`, root `/run/podman/podman.sock`; Kiri needs an
  explicit or env socket — auto-detect skips Kiri without one and an explicit `--runtime kiri`
  errors), checks/pulls **both** images (`--image`, default `limes:dev`; `--console-image`,
  default `limes-console:dev`), optionally records a host UI directory (`--ui-dist`;
  discovery is optional now and falls back to the image's `/ui`), picks the provider key, and
  writes:
  - config dir: `$HOME/.config/limes` on Unix, `%APPDATA%\limes` on Windows (or
    `--config-dir` / `LIMES_CONSOLE_CONFIG_DIR`), created `0700` if absent (an existing
    directory is accepted as-is);
  - `config.json` (`0600`): `{version:1, runtime, command, image, console_image, socket, ui_dist, listen}`
    — no token, no key, no key path; an older v1 file without `console_image`/`socket` still
    loads (defaults are derived at start);
  - `provider.key` (`0600`): the key with a trailing newline.
  The config dir and `provider.key` must be outside the console home (`$LIMES_HOME`, default
  `~/.limes`), and the home must not sit under the config dir; a same-directory, inside-home,
  key-inside-home or home-inside-config layout is refused. Setup's summary compacts Kiri's
  multi-line `kiri version` report to Kiri's own version (`kiri 0.3.3`) and names the console
  image and socket.
- `limes-console start [--no-open] [--detach]` is the **host bootstrap**, not a server. It
  reads `config.json`, re-checks the layout, key, runtime, socket and both images (no
  fallback, no pull), generates a fresh 32-byte token (64 lower-case hex, printed once, never
  saved to disk, never in the URL/argv/audit) and a fresh `LIMES_MCP_INTERNAL_TOKEN`, creates
  or reuses `limes-console-net`, and starts the console container named `limes-console` with
  `--network limes-console-net --network-alias limes-console` and
  `-p 127.0.0.1:<config port>:18991`. An owned `limes-console` (the three labels
  `app.kubernetes.io/name=limes`, `limes/console-role=console`,
  `limes/console-managed-by=limes-console`) is replaced first; a same-named container with
  other labels is foreign and refused untouched. The container runs as `--user 0:0` when the
  bootstrap is root, else the host `uid:gid` with the socket's group (`--group-add` on
  Docker/Kiri; Podman uses `--userns=keep-id`); SELinux `:z` is resolved on the host from
  `LIMES_LAUNCHER_SELINUX`; `LIMES_LAUNCHER_USER`, `LIMES_LAUNCHER_API_BASE` and
  `LIMES_LAUNCHER_API_STYLE` are forwarded when set. Mounts: state home → `/state` rw,
  config dir → `/config` ro, runtime socket → `/run/runtime.sock` ro, optional registry file
  → `/mcp/registry.json` ro and secrets dir → `/mcp/secrets` ro. It waits up to
  30 s for `GET /api/health` (printing redacted logs and removing the container on failure),
  and prints `URL: http://127.0.0.1:<port>/` and `Token: <token>`. Unless `--detach`, it then
  opens the browser unless `--no-open`/`LIMES_NO_BROWSER=1` and blocks (SIGINT/SIGTERM stops
  and removes the container it started; the container exiting on its own is an error).
  `--detach` returns after printing without opening the browser. **P2:** `start` also mints a
  bridge token, starts the local host bridge (state file `<home>/host-bridge.json`), waits for
  it and passes `LIMES_HOST_BRIDGE_URL`/`_TOKEN` into the container when healthy; a bridge
  failure warns and continues with `host_bridge: null`. Foreground `start` stops the bridge it
  started on exit; `--detach` leaves it for `down`. Operator settings are
  forwarded when set: `LIMES_CONSOLE_TOKEN_USER`, `LIMES_MAX_SESSIONS_PER_OWNER`,
  `LIMES_MAX_SPEND_USD_PER_OWNER` and `LIMES_RETENTION_DAYS`, plus
  `LIMES_TOOLHOST_URL`, `LIMES_TOOL_AUTO_GLOBAL` and `LIMES_TOOL_PROPOSALS` when set; the
  audit file is fixed to `/state/audit/usage.jsonl` inside the container (a host
  `LIMES_AUDIT_FILE` is ignored by `start`), and `serve` (hand-run or K8s) still honours its
  env's `LIMES_AUDIT_FILE`.
- `limes-console down [--config-dir DIR]` reads `config.json`, stops the local host bridge
  recorded in `<home>/host-bridge.json` (best-effort; also when the container is already
  absent) and removes that state file, then stops and removes the owned `limes-console`
  container, refuses a foreign one, and treats an absent container as ok; session containers
  and state files are untouched. There is no `status` subcommand on Linux; the Windows/Kiri
  launcher has one.
- `limes-console serve` (and the default with no command) is the in-container, env-driven
  mode: `LIMES_CONSOLE_TOKEN` is required; `LIMES_CONSOLE_TOKEN_USER` (default `operator`)
  labels the operator; `LIMES_LAUNCHER=socket` (with `LIMES_LAUNCHER_PROFILE=kiri|docker|podman`,
  `LIMES_LAUNCHER_SOCKET`, `LIMES_LAUNCHER_HOST_HOME`, `LIMES_LAUNCHER_NETWORK`,
  `LIMES_LAUNCHER_MCP_INTERNAL_URL`, `LIMES_MCP_INTERNAL_TOKEN`) or `LIMES_LAUNCHER=k8s`
  selects the launcher; quota, retention and audit variables configure the rest, and
  `LIMES_TOOLHOST_URL` / `LIMES_TOOL_AUTO_GLOBAL` / `LIMES_TOOL_PROPOSALS` configure the
  Phase 1 tool plane (see [docs/mcp.md](../docs/mcp.md#model-proposed-tools-adr-0033-phase-1)).
  The launcher points each agent's `LIMES_MCP_CATALOG` at
  `/state/mcp/catalogs/<session>.json`. Removed
  authentication-mode variables are ignored.

For a socket session, `POST /api/sessions/{id}/stop` sends the Engine API
`kill?signal=SIGUSR1` to the recorded agent container (`limes` is PID 1); Kubernetes stays
501. The socket launcher creates the sibling agent + gateway containers on
`limes-console-net`, derives binds from `LIMES_LAUNCHER_HOST_HOME`, accepts only workspaces
under the state root, and accepts only the launcher's existing labels. A local launch keeps
the usage-ledger rules: it mounts the audit directory read-write at `/audit` in the **gateway
container only**, and a root console/bootstrap applies the session/ephemeral/audit chown rules
below (a failed chown fails the start; a non-root run does not chown). K8s keeps its own
`/audit` volume.

**Legacy.** `LIMES_LAUNCHER=local|kiri|docker|podman` (the host-CLI launcher) and the hand-run
env-driven `serve` mode stay in the tree for compatibility and tests, but are not a deployment
shape; `limes-console setup`/`start` no longer serve on the host. The `kiri-socket` launcher
name remains accepted as an alias for `socket`.

Every flag and error is documented in [docs/local-first.md](../docs/local-first.md). The
command contract is the help text in `console/src/cli.mbt`.

## Local host bridge (P2)

Since v0.20.0 (**P2** of [ADR 0031](../docs/adr/0031-session-file-io-sources-workspace-artifacts.md);
protocol, limits and picker in [ADR 0034](../docs/adr/0034-local-host-bridge.md)) the Linux
host entry ships a **local-only loopback host bridge** for **Open a folder…** and **Save to
folder…**. The operator guide is
[local-first](../docs/local-first.md#the-local-host-bridge-p2-open-a-folder--save-to-folder);
the service view is [operations](../docs/operations.md#local-host-bridge); the Windows
counterpart is `tools/limes-launcher` (`lib/bridge.mjs`).

**What the console does — and does not do.** The console server is **read-only** with respect
to the bridge: it never calls it, never spawns it, never lists a host folder and never learns
a folder path. It only (a) validates two env values at startup, (b) reports them to the
authenticated browser at `GET /api/host`, and (c) continues to serve the existing upload,
session, artifact and workspace routes the browser uses. The token is never put in
`/api/health`, logs, errors, audit, DB rows, launch records, session env or catalogs; the
console token is never sent to the bridge.

**Env and validation (`console/core/config.mbt`).** `LIMES_HOST_BRIDGE_URL` and
`LIMES_HOST_BRIDGE_TOKEN` are both unset/empty (bridge off) or both set (on). `start`/`up`
mint a fresh token (32 random bytes → 64 lower-case hex), pass both values into the console
container only when the bridge came up, and never print/persist the token. A partial pair, a
URL that is not `http://` loopback (`127.0.0.1`/`localhost`/`[::1]`), or an empty/non-hex token
is a startup error **naming the variable** (never the value); `Config` Debug output redacts
the token. `host_bridge_url`/`host_bridge_token` are the only new config fields; existing
fields are unchanged, and `start` forwards the two env names only when enabled.

**`GET /api/host`.** Authenticated (`GET,HEAD` only, auth-before-404 as before); keeps
`files` and adds `host_bridge`:

```json
{"files": true, "host_bridge": {"url": "http://127.0.0.1:41234", "token": "<64 hex>"}}
{"files": true, "host_bridge": null}
```

`host_bridge` is `null` when both env vars are unset/empty — K8s, remote consoles, a
hand-run `serve`, or a local `start`/`up` whose bridge failed to start. It is never in
`/api/health` or any other route. The UI calls the bridge directly at `url` with
`Authorization: Bearer <token>` (CORS is restricted by the bridge to the console origins
`start`/`up` pass).

**Linux `bridge` command and lifecycle (`console/src`).**

```sh
limes-console bridge [--listen ADDR] [--allow-origin URL[,URL...]] [--picker CMD]
                     [--state-file FILE]
```

- Binds `127.0.0.1:<port>` only (default `127.0.0.1:0`, ephemeral), requires
  `LIMES_HOST_BRIDGE_TOKEN` (64 lower-case hex; exit 2 if missing/invalid; never printed or
  in argv), writes an optional `0600` atomic state file
  `{pid,url,origins,started_at}` (never the token), prints
  `limes-host-bridge listening on http://127.0.0.1:<port>`, and removes the state file on
  clean SIGTERM. `--picker CMD` overrides `LIMES_HOST_BRIDGE_PICKER`; Linux auto-detects
  `zenity --file-selection --directory` then `kdialog --getexistingdirectory`; a custom picker
  runs as a host-owned command (`/bin/sh -c`, filtered env + `LIMES_HOST_BRIDGE_PURPOSE`), its
  first stdout line is the chosen directory, cancel is a non-zero/empty result, and a missing
  picker is `503`. It serves the protocol in
  [ADR 0034 §2](../docs/adr/0034-local-host-bridge.md#2-browser--bridge-protocol-v1):
  `GET /health` (public), `POST /grants`, `GET /grants/{id}`,
  `GET /grants/{id}/files?path=…`, `POST /grants/{id}/plan` (save only) and
  `POST /grants/{id}/files?path=…&confirm=0|1` (save only).
- `start` stops any bridge recorded in `<home>/host-bridge.json`, mints the token, launches
  `bridge` as a detached child, waits up to 5 s for the state file and `/health`, and passes
  `LIMES_HOST_BRIDGE_URL`/`_TOKEN` only when healthy; a failure warns and continues without
  bridge env (`host_bridge: null`). Foreground `start` stops the bridge it started on
  exit/SIGINT/SIGTERM; `--detach` leaves it for `down`. `down` stops the recorded bridge
  (best-effort, even when the console container is absent) and removes the state file;
  session containers and state are untouched. `setup` and `serve` are unchanged.
- **No DB or audit work.** Grants live in bridge memory (max 64, oldest evicted; ids 32 hex;
  restart drops them); the bridge reads no `console.db`, writes no audit row and holds no
  console/provider token. `console.db` stays schema v4; the eleven `console_audit` actions are
  unchanged. Open a folder enters through the existing upload/create path (`attach` audit on
  Create; staging uploads are unaudited); Save to folder fetches artifacts through the
  existing `GET /api/sessions/{id}/artifacts/{aid}` (`artifact_download` audit) and changed
  files through the workspace download route (unaudited); bridge writes into the chosen folder
  are not console audit rows.

**Tests.** `console/src` bridge tests (17 new tests; package total 72→89) cover the protocol
over an in-process loopback `@http.Server` with fake picker dirs, the walker/skip/secret/
SHA-256 rules, limits, grants, read/plan/write, path/symlink checks, the picker/CLI, and
`start`/`down` lifecycle (fake process runner/state); `console/core` has 7 config/redaction
tests (67 total); `console/server` has the `/api/host` configured test (67 total);
`tests/host_bridge_tests.sh` (`just bridge-test`, 382 checks) drives the built binary end to
end; the Docker/CI-only container smoke (CI `packaging` + release `publish`) asserts `host_bridge` non-null on local `start`, bridge
`/health`, state file `0600`, `down` stopping it, and `null` where no bridge. The 43-case
golden harness is unchanged.

## Control-plane store: `console.db`

Phase 1 + P1a/P1b + Phase 1 tool sedimentation schema v2/v3/v4 of
[ADR 0032](../docs/adr/0032-sqlite-wal-control-plane-store.md) (and
[ADR 0033](../docs/adr/0033-model-proposed-tool-sedimentation.md)) moves the console's
structured control-plane facts into SQLite WAL. `console/db` (the sixth package) calls SQLite
through `moonbit-community/sqlite3@0.2.5` (Apache-2.0; vendored SQLite 3.49.1; native+wasm;
transitive `moonbitlang/async`, declared 0.22.7 and resolved 0.22.11) and owns schema
v1/v2/v3/v4, migrations and the legacy importer; it is statically linked into the console
binary. There are no C files
and no hand-written SQLite bindings in `console/db`; `ffi.mbt` is a thin package-private helper
over `@sqlite3` with only two libc `extern "C"` calls (`chmod` for the `0600` DB file, a no-op
on Windows, and `rename` for `.imported`). `console/launcher` and `console/core` call it;
`console/server` writes no files or launch/file-fact rows directly — its DB writes are project
rows (`/api/projects`) and tool/build/grant/control-event rows (`/api/tool-proposals`, `/mcp`)
through `console/db`, with artifact files written by `console/launcher/tools.mbt`. The
toolhost reads only the materialized `<home>/tools/active` directory and never reads/writes
`console.db`. The earlier in-repo SQLite 3.55.0
amalgamation, `native.c` and `LICENSE.sqlite` are gone; `scripts/check-console-security.sh`
allow-lists `console/db/*` for the `.imported` renames, and there is no vendored `sqlite3.c` to
exclude from the source scan. The client's tradeoffs (3.49.1, the old compile-time flags, the
static-link `libffi.a(sqlite3.o): unixDlOpen…` warning from the unreachable extension loader,
plus the pre-existing MoonBit core warnings) are recorded in
[ADR 0032](../docs/adr/0032-sqlite-wal-control-plane-store.md) and
[docs/limitations.md](../docs/limitations.md).

Tables (schema `user_version = 4`):

- `meta(key, value)` — migration flags (`legacy_imported`).
- `launches(seq, ts, session, request_id, record_json)` — append-only (triggers reject
  `UPDATE`/`DELETE`); indexes on `(session, seq)` and `(request_id, seq) WHERE request_id IS
  NOT NULL`. `record_json` is the exact launch-record JSON; `request_id` is not unique (stop
  copies repeat it; replay selects the newest row).
- `console_audit(seq, ts, user, action, session, ok)` — append-only; replaces
  `console-audit.jsonl` and holds the eleven actions: launch, stop, message, `attach`,
  `artifact_pin`, `artifact_download`, `human_file`, `git_push`, `project_create`,
  `project_update`, `project_delete`.
- `file_sessions(session, mode)` (`files`/`empty`/`repo`), `sources(... url, ref, commit)`
  (uploads or one Git row), `human_files(id, session, name, bytes, sha256, created_at;
  UNIQUE(session, name))`, `artifacts(... "from" IN ('outputs','pinned','declared'))`,
  `projects(id, name, repo_url, ref, instructions, created_at, updated_at)` — host-owned
  metadata; snapshot bytes stay files under `files/<session>/artifacts/`; human-file bytes
  stay on the human channel at `human/<session>/files/`; repo bytes (including `.git`) stay
  in the seed under `workspaces/<session>/`; a project's `project.md` is on the human channel.
  No Git token is stored in any table.
- `tools(id, name, version, description, manifest_json, manifest_sha256, wasm_sha256, entry,
  requested_permissions, status, scope, session_id, created_by, created_at, activated_at,
  revoked_at)` — one row per proposal (`status` pending/active/rejected/revoked; `scope`
  session/shared; `session_id` non-null iff session; unique `(name, version)` and one live
  name), `tool_builds` (build/digest/validation/artifact-dir rows), `capability_grants`
  (auto/operator grant, one unrevoked per tool) and append-only `control_events(seq, ts,
  actor, action, tool_id, session_id, detail_json)` with the six tool actions. Artifact bytes
  stay under `<home>/tools/candidates/` and `<home>/tools/active/`; the active directory is
  read-only for the operator toolhost. `control_events` is separate from the eleven
  `console_audit` actions.

The DB file is `<home>/console.db`, created `0600`; `console.db-wal` and `console.db-shm` sit
beside it. On every open: `journal_mode=WAL` verified (a filesystem that refuses WAL is a
clear error; no fallback), `synchronous=FULL`, `foreign_keys=ON`, `busy_timeout=5000`,
`wal_autocheckpoint=1000`. WAL needs a local POSIX filesystem (no NFS/SMB/RWX; Windows/Kiri
state root on a WSL ext4/Kiri volume, not DrvFs), so the console is one replica and K8s is
single-node in Phase 1; on K8s the DB is on the console's own `limes-console-state` PVC, not
on the shared session-records claim. Backups: SQLite `.backup`/`VACUUM INTO`, or stop the
console and copy DB **with** `-wal`/`-shm`. Legacy `launches.jsonl`, `console-audit.jsonl` and
`files/<session>/{sources,artifacts}.json` are imported once on first open (`BEGIN IMMEDIATE`,
torn/malformed entries skipped) and renamed `<name>.imported` best-effort; a rename failure is
a warning; the flag prevents re-import; a failed import returns the error and leaves the DB
unmarked. New sessions never write the legacy files. Rollback is manual (restore a backup, or
remove the DB and rename `.imported` files back, with the console stopped); there is no
automatic down-migration.

**Schema v2/v3/v4 (P1a/P1b/tool sedimentation).** `user_version = 2` adds `human_files` and
rebuilds `artifacts` so `from` also allows `declared`; `user_version = 3` adds nullable
`sources.url/ref/commit`, rebuilds `file_sessions` so `mode` also allows `repo`, and creates
`projects`; `user_version = 4` adds `tools`, `tool_builds`, `capability_grants` and
`control_events` with their unique indexes, checks and append-only triggers (existing tables
untouched; the four start empty). All migrations run on open inside one `BEGIN IMMEDIATE`
transaction and preserve existing rows (imported sources get `NULL` Git columns). A fresh DB
runs v1 → v2 → v3 → v4 and ends at v4; an older console refuses a newer DB (no downgrade), so
keep a pre-upgrade backup if the old binary may be needed. The legacy importer is unchanged
and still imports only `outputs`/`pinned` rows (a legacy `from:"declared"` entry is skipped).
`human_files` rows are in the DB on the console PVC while their bytes are on the human channel;
`projects`, Git source rows and tool records are in the DB; repo seeds, `project.md` and
`tools/candidates/` + `tools/active/` artifact bytes are files; back up the DB with the human
channel, repo seeds, snapshots, `tools/` and session records (a pushed branch lives in the
remote; `git.token` is a separate secret).

**What stays files:** artifact snapshot blobs, upload staging, upload and repo seeds
(including `.git`), `project.md`, ephemeral/diff, `sessions/<id>/` records,
`audit/usage.jsonl`, transcripts, the human channel (`inbox.jsonl`, P1a `human/files/`, P1b
`project.md`), pushed remote branches, MCP registry + global/per-session catalogs, config/keys
(`git.token`) and tool artifact bytes under `<home>/tools/`; tool proposal/build/grant/
control-event rows are DB rows.
`session.db`/`usage.db` are Phase 2; Postgres for multi-node/HA is Phase 3. The full rules
and limits are in
[docs/local-first.md](../docs/local-first.md#console-state-store-sqlite-wal),
[docs/operations.md](../docs/operations.md#console-state-store-sqlite-wal) and
[docs/limitations.md](../docs/limitations.md). `just moon-console-musl` proves the static
SQLite link; error text that used to name `launches.jsonl` now names `console.db`. The static
link is 7,454,320 bytes (`not a dynamic executable`) and emits the expected
`libffi.a(sqlite3.o): unixDlOpen: Using 'dlopen' in statically linked applications…` warning
from the unreachable extension loader plus the pre-existing MoonBit core warnings.

## Session files: uploads, sources, artifacts

P0/P0.1/P1a/P1b of [ADR 0031](../docs/adr/0031-session-file-io-sources-workspace-artifacts.md)
adds the session file store. Writes stay in `console/launcher/files.mbt`, `human_files.mbt`,
`artifact_manifest.mbt` and `git.mbt`; `console/server` streams uploads into the launcher and
reads everything else; `console/core` config is unchanged (`FileLimits` parses the
`LIMES_MAX_*`/`LIMES_UPLOAD_TTL_SECONDS` env vars in the launcher). The file-facts **metadata**
is in `console.db` (`file_sessions`, `sources` incl. Git columns, `human_files`, `artifacts`,
`projects`; schema v4, `artifacts.from` may be `declared`, `mode` may be `repo`); snapshot
bytes remain files, human-file bytes and `project.md` stay on the human channel, repo seeds
(including `.git`) stay in `workspaces/`, and the legacy JSON files are import-only.

- **Write ownership.** `console/launcher/files.mbt` writes the file-store bytes: upload
  staging under `<home>/uploads/<upload-id>/` (`meta.json`, `blob`), seed materialization
  (`<home>/workspaces/<session>/sources/…`), snapshot blobs under
  `<home>/files/<session>/artifacts/<id>/…`, P1a human-file bytes under
  `<home>/human/<session>/files/<name>` (`human_files.mbt`; dirs `0755`, files `0644` so a
  different-uid agent can read them; read-only at `/human/files/<name>` in the agent; not
  private/secret), P1b project instructions at `<home>/human/<session>/project.md` and repo
  clones at `<home>/workspaces/<session>/` including `.git` (`git.mbt`), and tool artifacts at
  `<home>/tools/candidates/<tl_id>/` and `<home>/tools/active/<name>/` (`tools.mbt`).
  `console/db` writes the metadata rows (`file_sessions`, `sources` incl. Git columns,
  `human_files`, `artifacts`, `projects`, and `tools`/`tool_builds`/`capability_grants`/
  `control_events`) — the only DB writer besides its legacy importer. File-fact rows/blobs,
  tool artifacts and catalogs are host-owned and outside the agent-writable
  `<home>/sessions/<session>/` record: on the local socket path the agent's `/state` bind is
  read-only, so it can read them but not modify them; on Kubernetes they stay on the
  console's own `/state` PVC (`limes-console-state`), not on the shared claim the session Pod
  mounts, so the Pod does not see them. **Human-file bytes are the exception:** they are on
  the human channel (`<home>/human/<session>/files/`), which is mounted read-only at `/human`
  in the agent and, on K8s, is the `limes-human-channels` claim; `human_files` rows and
  `project.md` stay there, while `projects`/Git source rows remain in `console.db` and the repo
  seed lives under `workspaces/<session>/` on the shared claim. `git.token` is read only by
  `git.mbt` and never written to any store. `sessions/<session>/` keeps the session record and remains model-writable as
  before. The server's upload handler calls `upload_append`; other routes only read except
  `/api/projects` (project rows via `console/db`, audited), `/mcp` and `/api/tool-proposals`
  (tool/build/grant/control-event rows via `console/db`; artifact files via
  `console/launcher/tools.mbt`), and reads/pins/downloads still require a resolvable session
  (record or launch record). `scripts/check-console-security.sh` allow-lists `console/db` for
  the `.imported` renames; there is no extra write exception, and the file store/tool artifact
  store added no package (the SQLite store is its own deliberate sixth package, `console/db`).
- **Create with files, a repository or a project.** `POST /api/sessions` accepts optional
  `sources: [{"kind":"upload","upload_id":"…"}]`, exactly one
  `sources:[{"kind":"git", url, ref?}]`, or `project_id`; one source mode only (uploads + Git,
  or project + sources, is 400), and repo/project creation requires `allow_shell: true` and
  the files capability (400 otherwise; tool-first sessions are refused). The UI
  makes shell consent explicit (P0.1): attaching files never ticks or locks **Run commands**;
  the person ticks it, Create is disabled with a hint (and Ctrl/⌘+Enter is refused) until
  they do, and removing the last file resets it to off. The handler resolves the session id,
  validates the staged uploads, materializes the seed and saves the source rows in
  `console.db` (`file_sessions` + `sources`) **before** `launcher.start`, passes
  `session: Some(id)`, then cleans consumed staging and records `attach` in `console_audit`;
  on launch failure it rolls the seed and the DB rows it created back best-effort, records
  `attach` ok=false and keeps staging for retry. `request_id` replay reads the newest launch
  row for that id from `console.db` and returns the original session without re-materializing.
  For a repository/project the handler resolves the id, calls
  `materialize_repo_source`/`materialize_project_source` (clone into `workspaces/<session>/`
  incl. `.git`, resolved 40-hex commit, seed cap 128 MiB, 120 s timeout; project instructions
  → `human/<session>/project.md`), saves `file_sessions.mode="repo"` + one `sources` Git row,
  then starts; clone/materialize failure rolls the seed/row/`project.md` back, and a launch
  failure rolls the repo source/project state back best-effort. `project_id` is added to the
  launch record (and session list/detail JSON) only for project sessions.
- **Repository sources and Projects (P1b).** `GET/POST /api/projects` and
  `GET/PUT/DELETE /api/projects/{id}` (exact routes; `Allow` `GET,POST` / `GET,PUT,DELETE`;
  body `{name, repo_url, ref?, instructions?}`; name 1–100 bytes no control, URL/ref via the
  Git validators, instructions ≤16,384 bytes; `PUT` full replace; unknown id 404 `no project
  with id "<id>"`; create/update/delete audited). `DELETE` removes only the project row.
  Git URLs are `https`/`http`/`file` only (no SSH, no userinfo, no leading `-`); refs are
  branch/tag (shallow `--depth 1`) or 7–40 hex commit (full clone + detached checkout); branch
  (push) is 1–200 bytes of `[A-Za-z0-9._/-]`, no traversal/`..`/`//`/`.lock`/`refs/`, default
  `limes/<session>`. Token resolution: `LIMES_GIT_TOKEN` → `LIMES_GIT_TOKEN_FILE` (explicit;
  missing/unreadable/empty errors) → sibling `git.token` of `LIMES_PROVIDER_KEY_FILE`
  (config-dir `git.token` locally; absent → anonymous; unreadable → error) → anonymous;
  `LIMES_GIT_USERNAME` default `x-access-token`. The token is passed only into the `git`
  child env (redacted from errors, filtered out of session children, never argv/logs/DB/
  sources/launch records/gateway/agent env); clone/push use a 120 s timeout.
- **Export patch and push (P1b).** `GET/HEAD /api/sessions/{id}/export/patch` returns the
  host-written `workspace.diff` as `text/plain; charset=utf-8`, `Content-Disposition:
  attachment; filename="limes-<id>.patch"`, `nosniff`. **404 only when the host has not
  written `workspace.diff` yet** (`no diff has been written for session "<id>" yet` — e.g. a
  running session or one with no record); a **finished session with no changes has an empty
  `workspace.diff`**, so `/diff` and `/export/patch` both return **200 with an empty body**
  (an empty attachment); 413 over the 16 MiB diff read bound; unaudited. `POST
  /api/sessions/{id}/push` takes `{branch?}` (bad body/branch → 400), requires a repo session
  (409 `session "<id>" has no git repository source`), not running (409 `… is still running:
  stop it before pushing`), a working copy (409 `the working copy … is gone; nothing to
  push`), and changes beyond the source commit (409 `no changes to push: …`; **no remote
  branch is created**); the launcher stages/commits in `ephemeral/<session>/work` with author
  `Limes <agent@localhost>` and message `limes: session <id>`, then pushes
  `HEAD:refs/heads/<branch>` without force (remote/auth/push failure → 409 `push failed for
  branch "<branch>": …`, redacted). Success is `200 {session, branch, commit, pushed:true}`;
  `git_push` audits true/false (never the token). The seed, `workspace.diff` and source row
  are not changed.
- **Human files (P1a).** `GET/POST /api/sessions/{id}/human-files` (exact path,
  `Allow: GET,POST`; `/human-files/` and extra segments are 404). `GET` returns `{session,
  files:[{id,name,path,bytes,sha256,created_at}]}` in insertion order (`path` =
  `/human/files/<name>`), unaudited. `POST` takes `{upload_id}`, checks the files capability
  (400), session scope (404), the K8s human claim (same 501 check as `POST /messages` when
  the launch record's `human_claim` is missing/mismatched; local/socket no check), then calls
  `attach_human_file`: running session required (409 with the `human files need a running
  session: …` prefix), completed/expired/pending/bad upload → 400 (shared upload validation),
  normalized nested names; same name → 409, count/total → 409, per-file/total bytes → 413;
  writes the blob `0644` under `0755` dirs (a pre-existing human-directory mode is preserved;
  these are agent-readable and **not secret**, unlike the `0600` DB/staging), inserts the
  `human_files` row (`hf_<24 hex>`), consumes staging on success, rolls the blob/dirs back on
  DB failure and keeps staging on a failed attach. The channel is mounted read-only in the
  agent, so it still cannot write or overwrite; the launcher is the only writer. Success is `201 {"file":{…}}`; attaching writes **no** inbox line, does not
  change sources/seed/workspace, and has no delete/rename/overwrite endpoint. `GET
  /api/host` is unchanged (`files` covers human files too); the composer's **Attach file**
  control is enabled only when `send_message`, running and `files: true`.
- **Model-declared artifacts (P1a).** The optional `outputs/artifacts.json` manifest is read
  at snapshot time; a declared path under `outputs/` replaces the convention `from:
  "outputs"` row (declared title wins), a declared path elsewhere adds a `from: "declared"`
  row; malformed/invalid/duplicate/missing/non-regular/symlink/outside entries and the
  manifest itself are skipped, the manifest is capped at 256 KiB and entries at
  `LIMES_MAX_ARTIFACTS`; same-sha keeps the id and updates `from`/`title`, changed sha
  replaces, history is kept. Declared files over `LIMES_MAX_ARTIFACT_BYTES` fail with the
  `too_large: artifact "<path>" …` message; rows are saved transactionally. There is no MCP
  `record_artifact` tool or new binary (the toolhost has no workspace mount); the manifest is
  model-authored input and the snapshot rows/bytes are host-owned facts.
- **Upload streaming exception.** `PUT /api/uploads/{id}/content` is the one request body
  that bypasses the 64 KiB JSON reader: it streams raw bytes (`application/octet-stream` or
  absent; 415 for another content type) in chunks into `upload_append`, enforces the declared
  `size` and `LIMES_MAX_UPLOAD_BYTES` (413), verifies the hash on finish, and rejects an
  already-complete upload with 409. `POST /api/uploads` and `POST /api/sessions` still use
  the JSON reader.
- **Capability gate.** `GET /api/host` returns `{"files": <bool>, "host_bridge": null}` on
  K8s/remote/no bridge env, or `{"files": <bool>, "host_bridge": {"url":"http://127.0.0.1:<port>","token":"<64hex>"}}`
  when the local host entry started the P2 bridge (`start`/`up`); `host_bridge` is never in
  `/api/health` or any other route. `files` is true for the `socket` launcher and for `k8s`
  with `LIMES_LAUNCHER_STATE_PVC`, false for `none`, legacy local or K8s without the claim.
  When `files` is false, uploads are
  refused with 400 (capability message naming the missing shared state root/claim). A create
  with `sources` or `project_id` is refused with 400 on K8s without the claim and on the
  legacy local launcher, but the read-only `none` launcher keeps its existing **501**
  (`readonly_501`): its read-only check runs before JSON parsing, so even an invalid body is
  501 there. `POST /human-files` is 400 when `files` is false; its composer control is
  disabled with a title; on K8s an unreachable human claim is 501 (same as messages). The UI
  hides the file, repository and project controls when `files` is false and makes no file
  request.
- **Read surface.** Bounded `GET …/workspace` tree (`{session, root, running, diff, entries,
  skipped, truncated}`) and `GET …/workspace/file?path=…[&download=1]` (normalized path, no
  symlink following, 415 unsupported preview, 413 over `LIMES_MAX_PREVIEW_BYTES`),
  `GET …/sources` (`{session, sources}`; from `console.db` `sources`; a Git entry adds
  `url`/`ref?`/`commit` with `path:""`, `bytes:0`, `sha256:""`; `…/sources/{sid}/content` for
  a Git source is 400 `source "<sid>" is a git repository, not a downloadable file`),
  `GET/HEAD …/export/patch`, `GET …/diff`
  (`text/plain; charset=utf-8`; 404 JSON only before the host has written the diff, 200 with
  an empty body for a finished no-change session), `GET/POST …/artifacts`
  (`{session, artifacts}`; rows from `console.db`, lazy snapshot of `outputs/` into
  `files/<id>/artifacts/` when the session is not running; pin returns
  `201 {artifact, created:true}` / `200 {artifact, created:false}`),
  `GET …/artifacts/{aid}` and `…/preview`. A session counts as **not running** when its launch
  row in `console.db` has `stopped_at` or `sessions/<id>/meta.json` status is terminal (`done`,
  `failed`, `cancelled`, `interrupted`). Downloads are `Content-Disposition: attachment`
  (percent-encoded `filename*`) with `X-Content-Type-Options: nosniff`; previews are
  `text/plain; charset=utf-8` or raster images only (magic-byte checked); HTML/SVG are source
  text, PDFs/Office files download-only. IDs are `up_`/`src_`/`art_`/`hf_`/`prj_` + 24
  lowercase hex; a malformed id is 400. `created_at`/`expires_at`/`mtime` are numeric Unix
  seconds.
- **Audit.** The `console_audit` table in `console.db` (append-only; legacy
  `console-audit.jsonl` imported once) holds the **eleven** actions: launch, stop, message,
  `attach`, `artifact_pin`, `artifact_download`, `human_file`, P1b `git_push`,
  `project_create`, `project_update` and `project_delete` (session/project id + success; never
  bytes, instructions or tokens). An artifact download `GET` audits `artifact_download` with
  `ok` true/false; `HEAD` is metadata only and writes no audit row. `human_file` records
  `ok: true` on a successful attach and `ok: false` on a failed attach attempt that reached the
  attach step (a malformed body, files-off, unknown session or unreachable K8s human channel is
  refused before the attempt and not audited). `git_push` records `ok: false` for a failed
  push after auth/scope; project create/update/delete record `ok: false` on a failed store
  step or missing id after body validation (validation failures are refused before the
  action). Source downloads, previews, `GET …/human-files` and `GET/HEAD …/export/patch` are
  not audited.

| method and path | handler notes |
|---|---|
| `POST /api/uploads` | JSON `{name, size, sha256?}` → 201 `{upload_id, name, size, expires_at}`; 400 when `files` is false |
| `PUT /api/uploads/{id}/content` | raw streamed bytes → 200 UploadInfo `{upload_id, name, size, bytes, state, sha256, created_at, expires_at}`; 413 over size/limit, 415 wrong content type, 409 already complete, 404 unknown id |
| `DELETE /api/uploads/{id}` | drop staging only (idempotent) → 204 empty |
| `GET /api/sessions/{id}/human-files` | `{session, files}` from `console.db` `human_files` (`path` = `/human/files/<name>`); unaudited |
| `POST /api/sessions/{id}/human-files` | attach `{upload_id}` to a running session → 201 `{file}`; 409 not running/conflict, 413 too large, 400 bad upload/files off, 501 K8s human channel unreachable; audits `human_file` |
| `GET /api/sessions/{id}/sources` | `{session, sources}` from `console.db` `sources`; no bytes; a Git entry adds `url`/`ref?`/`commit` |
| `GET /api/sessions/{id}/sources/{sid}/content` | attachment from the seed; not audited; a Git source is 400 (`… is a git repository, not a downloadable file`) |
| `GET /api/sessions/{id}/export/patch` | HEAD too: `workspace.diff` as `limes-<id>.patch` attachment, `text/plain; charset=utf-8`, `nosniff`; 404 only before the host has written the diff, **200 with an empty body** (empty attachment) for a finished no-change session, 413 over the diff read bound; unaudited |
| `POST /api/sessions/{id}/push` | person action `{branch?}` → 200 `{session, branch, commit, pushed:true}`; 409 no repo/running/missing work copy/no changes (no remote branch created)/remote failure, 400 bad body/branch; audits `git_push` |
| `GET /api/projects` | `{projects:[{id,name,repo_url,ref?,instructions,created_at,updated_at}]}` newest first |
| `POST /api/projects` | create `{name, repo_url, ref?, instructions?}` → 201 `{project}`; audits `project_create` |
| `GET /api/projects/{id}` | `{project}`; 404 `no project with id "<id>"` |
| `PUT /api/projects/{id}` | full replace (same body) → 200 `{project}`; audits `project_update` |
| `DELETE /api/projects/{id}` | delete only the project row → 204; audits `project_delete` |
| `GET /api/sessions/{id}/workspace` | `{session, root, running, diff, entries[], skipped[], truncated}` |
| `GET /api/sessions/{id}/workspace/file?path=…[&download=1]` | preview or attachment; GET/HEAD |
| `GET /api/sessions/{id}/diff` | `text/plain; charset=utf-8`; 404 JSON only before the host has written it; 200 with an empty body for a finished no-change session; bounded read |
| `GET /api/sessions/{id}/artifacts` | `{session, artifacts}`; lazy `outputs/` + declared-manifest snapshot when not running |
| `POST /api/sessions/{id}/artifacts` | pin `{path, title?}`; 201 `{artifact, created:true}` / 200 `{artifact, created:false}`; audits `artifact_pin` |
| `GET /api/sessions/{id}/artifacts/{aid}` | attachment; GET audits `artifact_download` (ok true/false), HEAD does not audit |
| `GET /api/sessions/{id}/artifacts/{aid}/preview` | safe preview; 415/413 |
| `GET /api/host` | `{"files": <bool>, "host_bridge": null}` or, with the local host bridge running, `{"files": <bool>, "host_bridge": {"url":"http://127.0.0.1:<port>","token":"<64hex>"}}`; K8s/remote stays `null` |

The operator guide for the flow, limits and views is
[docs/local-first.md#files-and-outputs](../docs/local-first.md#files-and-outputs); the
state-root/audit/K8s/backup story is
[docs/operations.md#session-files-and-outputs](../docs/operations.md#session-files-and-outputs).
The `FileLimits` defaults are `LIMES_MAX_UPLOAD_BYTES` 32 MiB,
`LIMES_MAX_SESSION_SOURCE_BYTES` 128 MiB, `LIMES_MAX_SOURCES` 200,
`LIMES_MAX_ARTIFACT_BYTES` 32 MiB, `LIMES_MAX_ARTIFACTS` 200, `LIMES_UPLOAD_TTL_SECONDS`
3600, `LIMES_MAX_PREVIEW_BYTES` 2 MiB, `LIMES_MAX_TREE_ENTRIES` 2000 and
`LIMES_MAX_TREE_DEPTH` 8. Human files share the source limits (per-file `LIMES_MAX_UPLOAD_BYTES`,
count `LIMES_MAX_SOURCES`, total `LIMES_MAX_SESSION_SOURCE_BYTES`); the manifest has a fixed
256 KiB cap and is bounded by `LIMES_MAX_ARTIFACTS`; Git/project sessions reuse
`LIMES_MAX_SESSION_SOURCE_BYTES` for the whole seed (including `.git`) and add fixed bounds
(URL 1–2048, ref/branch 200, project name 1–100, instructions 16,384 bytes, clone/push
timeout 120 s). `limes-console start` forwards those nine
from the host when set; `serve`/Kubernetes read them from the console container env; the
Windows/Kiri launcher does not forward them yet.

## Hard contract (must not drift)

- HTTP routes, JSON field names, error shapes, status codes; `/api/health` and the static page
  shell are public; every other `/api/*` path authenticates before 404; static paths cannot
  escape `LIMES_UI_DIST`. The API surface is `/api/health` (public), `/api/sessions*`,
  `/api/uploads*` (`POST /api/uploads`, `PUT /api/uploads/{id}/content`,
  `DELETE /api/uploads/{id}`), `/api/sessions/{id}/sources*`, `/api/sessions/{id}/workspace*`,
  `/api/sessions/{id}/diff`, `/api/sessions/{id}/artifacts*`, `/api/sessions/{id}/human-files`,
  `/api/sessions/{id}/export/patch`, `/api/sessions/{id}/push`, `/api/projects`,
  `/api/projects/{id}`, `/api/retention*`, `GET /api/tools`,
  `GET,HEAD /api/tool-proposals`, `GET,HEAD /api/tool-proposals/{id}`,
  `POST /api/tool-proposals/{id}/grant|reject|revoke`, and `GET /api/host` (also `HEAD` where
  they are reads; operator bearer token required for everything except health; `POST
  /api/uploads` allows `POST` only, `PUT` only for upload content). `POST /mcp` is the
  separate model-facing control endpoint: internal bearer `LIMES_MCP_INTERNAL_TOKEN` plus
  `x-limes-session-id`, not the operator token; any non-POST gets 405 `Allow: POST` after
  auth. The three operator tool POSTs return 200 `{"tool": view}`; `GET /api/tools` remains
  the operator-registry view while DB tools are managed via `/api/tool-proposals`.
- `POST /api/sessions` accepts an optional opaque `request_id` (1–128 bytes, refused with 400
  when blank, oversized or not a string). The id is stored verbatim with the launch record in
  `console.db` (`launches.request_id`; replay uses the newest row), so repeating the same
  request returns the first result — `201` with the
  original `session`/`backend`/`containers` plus `"replayed": true` — without starting
  anything, writing a second launch record or consulting quotas. A first-time response carries
  no `replayed` field; a new intent on the same session id is still a `409`. Deduplication
  covers sequential duplicates only: two simultaneous requests are not serialised (the console
  is single-operator), and a reused key intentionally returns the first result
  ([ADR 0025](../docs/adr/0025-durable-facts-from-mainstream-engines.md)).
- `POST /api/sessions/{id}/messages` accepts an optional opaque `request_id` with the same
  rule as create (1–128 bytes; refused with 400 when blank, oversized or not a string). The
  accepted key is recorded in `requests.jsonl` beside the session's resolved human inbox
  (`human/inbox.jsonl`), one compact `{"request_id":"…"}` line per message; repeating the
  same key for that session returns `200` with `{"ok": true, "replayed": true}` and appends
  nothing — no inbox line, no continuation, no audit row — while a first-time response stays
  `{"ok": true}`. The message is written (the inbox line, or the Kiri continuation task)
  before the sidecar line: if the sidecar write fails the response is a `500` saying the
  message was written but the key was not recorded, so a retry may duplicate it
  (at-least-once). Keys are per session and cover
  sequential duplicates only: two simultaneous requests are not serialised (single-operator
  console), and a reused key intentionally returns the first result
  ([ADR 0025](../docs/adr/0025-durable-facts-from-mainstream-engines.md)).
- `LIMES_*` variables, defaults and error text; the single shared bearer token
  (`LIMES_CONSOLE_TOKEN`) and operator label (`LIMES_CONSOLE_TOKEN_USER`, default
  `operator`); quotas, retention, audit and launcher variables; removed
  authentication-mode variables are ignored.
- Session files and control-plane store: `sessions/<session>/` record files — `meta.json`,
  `memory/transcript.json`, `human/inbox.jsonl` (with the sibling `requests.jsonl` intake
  sidecar), `log/tasks/index.jsonl`, `exec.jsonl`, `host.pid`/`.lock`; P1a human-file bytes
  under `human/<session>/files/<relpath>` (`0755` dirs/`0644` files so a different-uid agent
  can read them; read-only at `/human/files/<relpath>` in the agent; not secret); P1b
  `project.md` under `human/<session>/project.md` (`0644`, operator-authored, read-only at
  `/human/project.md`); `console.db` (+ `-wal`/`-shm`; schema v4 tables `launches` (optional
  `project_id`), `console_audit`, `file_sessions` (`files`/`empty`/`repo`), `sources` (uploads
  or one Git row with `url`/`ref`/`commit`), `projects`, `human_files`, `artifacts` (`from` ∈
  `outputs`/`pinned`/`declared`), `tools`/`tool_builds`/`capability_grants`/append-only
  `control_events`, `meta`); snapshot blobs under
  `files/<session>/artifacts/<artifact-id>/…`; upload seeds under
  `workspaces/<session>/sources/` or a repo clone (including `.git`) at
  `workspaces/<session>/`; upload staging under `uploads/<upload-id>/`; tool artifacts under
  `tools/candidates/<tl_id>/` and `tools/active/<name>/`; plus `usage.jsonl`,
  `mcp/catalog.json` and per-session `mcp/catalogs/<session>.json`; `git.token` lives in the
  config dir, never the state root or DB. Legacy-only (imported once, then `.imported`):
  `launches.jsonl`, `console-audit.jsonl`, `files/<session>/{sources,artifacts}.json` —
  never the live store for new sessions. `console.db` is `0600`, WAL verified, and errors
  that used to name `launches.jsonl` now name `console.db`.
- Security: the provider key never enters argv, the agent environment or logs; `serve` never
  prints the environment token, while `start` prints its freshly generated token exactly once
  and no token is written to disk; only the allow-listed files are written, and the session
  file store's writes all go through `console/launcher/files.mbt`, `human_files.mbt`,
  `artifact_manifest.mbt`, `git.mbt` and `tools.mbt` under the state root (human files/declared
  snapshots/repo seeds/tool artifacts never enter the agent-writable record; the human channel
  is read-only to the agent; `<home>/tools/active` is read-only for the operator toolhost); the
  control-plane DB's writes all go through `console/db` (allow-listed for the `.imported`
  renames; with the community SQLite client there is no vendored `sqlite3.c` to exclude from
  the scan), it is `0600` and host-owned outside the agent's write reach, and `console/server`
  opens no DB write except project rows for `/api/projects` and tool/build/grant/control-event
  rows for `/api/tool-proposals`/`/mcp` through `console/db` (artifact files via
  `console/launcher/tools.mbt`); the toolhost never reads or writes `console.db`; the
  declared manifest is model-authored input the snapshot reads tolerantly and never treats
  as instructions; the P1b Git token is read only by `console/launcher/git.mbt`, enters only
  the `git` child env, is redacted from errors and never appears in argv/logs/DB/sources/
  launch records/the gateway/the agent; repo URLs reject credentials, SSH and a leading `-`;
  `project.md` is operator-authored environment input, not prompt injection, and the agent
  mount is read-only;
  uploads stream raw bytes past the 64 KiB JSON cap, every other body stays capped; previews
  never execute uploaded content on the console origin (UTF-8 text as
  `text/plain; charset=utf-8`, raster images only; HTML/SVG as source text; everything else
  attachment download), no token appears in a URL, downloads carry `Content-Disposition:
  attachment` and `X-Content-Type-Options: nosniff`, and paths are normalized,
  workspace-relative, bounded and never follow symlinks; soft stop is
  explicit per launcher (a socket session sends Engine API `kill?signal=SIGUSR1` to the agent
  container where `limes` is PID 1; the legacy `local` backend checks `host.pid` and sends
  SIGUSR1; Kubernetes returns 501); token comparisons are constant-time. Owner fields are
  attribution for the operator: there is no per-user visibility filter and no administrator-only
  gate, so every session under the home is visible to the token holder.
- `SessionHandle.backend` and the launch record's `backend` (in `launches.record_json`) stay
  `local` or `k8s`; `LIMES_LAUNCHER=socket` (alias `kiri-socket`) is the single-host launcher
  backend, and
  `LIMES_LAUNCHER=kiri|docker|podman|local` is the legacy host-CLI local runtime profile.
- `scripts/check-console-security.sh` enforces the module boundaries: provider key names
  live only in `console/launcher`, `console/src`, the console provider control plane
  (`console/core/provider.mbt`) and its internal lease handler; only launcher/setup spawn a
  process; writes are allow-listed per module; MoonBack is imported only by
  `console/server`.

### Tool artifact metadata

An MCP server entry in the operator registry may carry an optional `artifact` object,
operator-supplied from the artifact's `tool.manifest.json`. The console records that
metadata (name, version, description, runtime, `inputSchema`, permissions, `sourceSha256`,
`wasmSha256`, `visibility`) in the same registry as the server — no second registry — and
serves it read-only at `GET /api/tools`, which reports each artifact's `server` and
effective `allowedSessions`. `visibility: "shared"` keeps the rule that no `sessions` entry
means every session; `visibility: "session"` requires an entry, so no entry means nobody.
The response is secret-free: it never includes server URLs, auth headers, credentials,
secret directories, file paths or the console token. The console records metadata only; it
does not execute tools or spawn `limes-toolhost` ([docs/mcp.md](../docs/mcp.md#artifact-metadata-and-get-apitools),
[ADR 0017](../docs/adr/0017-tool-artifacts-and-toolhost.md), [ADR 0018](../docs/adr/0018-toolhost-lifecycle.md)).
`GET /api/tools` remains the operator-registry view; DB tools are managed via
`/api/tool-proposals` and never appear there. The browser UI's **Proposals** view
(`ui/src/proposals.mbt`, wired in `ui/src/main.mbt`) is the operator UI over those same
`/api/tool-proposals` endpoints: it reads the list and posts grant/reject/revoke, shows facts
(including active `served`), and offers no ranking, auto-grant, edit form or bulk approval.
It is separate from the read-only **Tools artifacts** panel (`GET /api/tools`, unchanged).

### Model-proposed tools (ADR 0033, Phase 1)

The console synthesizes `limes_control` (tool `tool.propose`) when `LIMES_TOOL_PROPOSALS` is on
(default) and `LIMES_LAUNCHER_MCP_INTERNAL_URL` is set; the gateway adds `x-limes-session-id`
only for that lease. `POST /mcp` authenticates with `LIMES_MCP_INTERNAL_TOKEN` + that header,
accepts JSON-RPC `tools/call tool.propose` and validates/copies the artifact via
`console/launcher/tools.mbt` into `<home>/tools/candidates/<tl_id>/` before writing DB rows.
Pure-compute (`permissions_empty`) proposals auto-activate (`session` scope; shared only with
`LIMES_TOOL_AUTO_GLOBAL=1`); capability-bearing ones stay pending. The operator API lists and
transitions them (`GET,HEAD /api/tool-proposals`, `GET,HEAD /api/tool-proposals/{id}`,
`POST .../{id}/grant|reject|revoke` → 200 `{"tool": view}`; 400/404/409/500 as elsewhere), with
`control_events` (append-only, six actions) separate from `console_audit`. Active tools are
materialized to `<home>/tools/active/<name>/` (or removed on revoke); `LIMES_TOOLHOST_URL`
makes them catalog servers `limes_tool_<name>` at `<base>/mcp/<name>` (unset = `served:false`,
not listed/callable); per-session catalogs are `<home>/mcp/catalogs/<session>.json` and the
global file stays the default. The operator pre-provisions `limes-toolhost serve --tools-dir
<active dir>` once; it never reads `console.db`. Reserved names `limes_control`/`limes_tool_*`
are rejected in the operator registry. The **Proposals** view (v0.19.1) is the operator UI for
these tools; there is no registry UI and no auto-capture/counter/implicit `reusable`,
auto-deopt, executor routing, workspace tools, partial narrowing or `value_ref` broker; the
manual `register`/registry path remains for external/manual artifacts.
See [docs/mcp.md](../docs/mcp.md#model-proposed-tools-adr-0033-phase-1) and
[ADR 0033](../docs/adr/0033-model-proposed-tool-sedimentation.md).

## Decisions

- **Home and config are separate.** The home is `$LIMES_HOME` else `~/.limes`
  (`%USERPROFILE%\.limes` on Windows) for the host, CLI, Rust session crate and MoonBit
  console. `config.json`/`provider.key` live in the platform config dir instead, so the home
  mounted read-only into a launched agent never exposes the key directory.
- **Single-operator authentication**: `LIMES_CONSOLE_TOKEN` is a shared bearer token;
  `LIMES_CONSOLE_TOKEN_USER` (default `operator`) labels the operator on owner and audit
  fields. Token comparison is constant-time. There are no per-user identities, alternate
  authentication modes, or administrator-only endpoints; owner fields on launch records,
  console audit rows and the gateway ledger are attribution (and quota input), not access
  control. Records the console creates carry the operator label; sessions started by the CLI
  or another console may be ownerless (null).
- **One MoonBack contact point**: only `console/server` imports `moonbitlang/moonback`; token
  and config, launcher and session logic stay framework-free and testable without a socket.
- **Two session readers**: Rust `limes-session` serves the CLI and `limes watch`; MoonBit
  `console/session` serves the console. The golden harness and shared fixtures pin observable
  parity; unifying the CLI and console on one reader is future work.
- **One environment parser**: `console/core` parses all `LIMES_*` variables, including the
  launcher aliases and the runtime/user/SELinux/pull knobs; the launcher receives a mapped
  settings value rather than reading env itself.
- **Containerized console**: the console server always runs in a container in a deployment
  (`limes-console:dev`; `limes-console-kiri:dev` is an optional no-`kubectl` slim image). The
  host entry (`setup`/`start`/`down` on Linux, `tools/limes-launcher` on Windows/Kiri) writes
  `config.json` + `0600` `provider.key` outside `$LIMES_HOME`, probes the runtime/socket and
  both images, and starts the console container on `limes-console-net`; `start` generates and
  prints the console token once, never writes it to disk, and opens the base URL (never a
  token URL); `serve` is the in-container env-driven entry. Kubernetes is not configured by
  `setup`/`start`; it runs the same image with `LIMES_LAUNCHER=k8s`
  ([ADR 0030](../docs/adr/0030-containerized-console-and-socket-launcher.md)).
- **Launcher backends**: the single-host **socket launcher** (`LIMES_LAUNCHER=socket`, alias
  `kiri-socket`) speaks the Docker Engine API over a Unix socket with
  `LIMES_LAUNCHER_PROFILE=kiri|docker|podman`; the console and sessions share
  `limes-console-net`; `LIMES_LAUNCHER_HOST_HOME` is the daemon-visible state root and only
  workspaces under it are accepted. It is generalized from the Kiri socket path, so the
  profile no longer refuses Docker/Podman; Podman adds `keep-id` and SELinux `:z` is
  profile-based. `LIMES_LAUNCHER=k8s` creates Pods; `none` is read-only; the legacy host-CLI
  profiles (`local`/`kiri`/`docker`/`podman`) stay for compatibility/tests.
- **Runtime profiles**: Kiri is the socket launcher's default profile, Docker the fallback,
  Podman supported; all pass `--user <LIMES_LAUNCHER_USER>` (default `1000:1000`; verified on
  Kiri 0.3.3 with `1000:1000` and `0:0`). Kiri remains root-equivalent, so Kiri-launched
  agents are treated as downweighted.
- **Session file store stays in `console/launcher`; the SQLite store is the deliberate sixth
  package.** Uploads, sources, workspace reads and snapshot blobs are written only by
  `console/launcher/files.mbt` (with `git.mbt` for P1b) under the state root; the server
  streams upload bytes in and reads everything else out. Materialization happens in the
  `POST /api/sessions` handler before `launcher.start`, with the session id resolved first;
  file, repository and project sessions require `allow_shell: true`, granted only by the
  person's explicit **Run commands** tick (attaching files or choosing a repo/project never
  selects it, P0.1/P1b), and `fsWrite = allow_shell`
  ([ADR 0031](../docs/adr/0031-session-file-io-sources-workspace-artifacts.md)). Host file
  facts = `console.db` rows + `files/<session>/artifacts/` blobs; repo seeds (including `.git`)
  and `project_id`/Git rows join them; on K8s the DB/snapshots stay on the console's own PVC,
  file/repo seeds need `LIMES_LAUNCHER_STATE_PVC`; human-file attach and messages need the
  human claim (501 when the launch record's `human_claim` is missing/mismatched); `project.md`
  is written under `<home>/human/` and reaches the Pod only when that claim is shared (a
  project session still starts without it, but the agent does not see the file; no separate
  refusal); `GET /api/host` reports `files` and `host_bridge: {"url","token"} | null` (the
  object on a local host with the P2 bridge running, `null` on K8s/remote/no bridge env; P3
  connectors pending). See [Local host bridge (P2)](#local-host-bridge-p2).
- **P1a human files and declared artifacts (ADR 0031 P1a update).** Human files are a separate
  data class: `human_files` rows in `console.db` and bytes on the human channel
  (`human/<session>/files/`, dirs `0755`/files `0644` so a different-uid agent can read them;
  read-only `/human/files/<name>` in the agent; K8s human claim `limes-human-channels`; not
  private/secret), written only by `attach_human_file` for a running session; they are
  not sources, send no auto message, share the source limits, allow nested names, refuse
  overwrite (409) and have no delete in P1a; P1a added `human_file` (the seventh action;
  P1b adds `git_push` and the three `project_*` actions).
  `record_artifact` is realized as the optional model-written `outputs/artifacts.json`
  manifest (not an MCP tool or binary — the toolhost has no workspace mount): valid
  declarations become `from: "declared"` snapshots (a declared path under `outputs/` replaces
  the convention `from: "outputs"` row; declared titles win; malformed/missing/symlink/
  outside/duplicate entries and the manifest itself are skipped; 256 KiB manifest cap and
  `LIMES_MAX_ARTIFACTS` entry cap). `outputs/` and pin are unchanged; an MCP
  `record_artifact` call remains future.
  **[ADR 0031](../docs/adr/0031-session-file-io-sources-workspace-artifacts.md).**
- **P1b Git/Projects/patch/push (ADR 0031 P1b update).** `git` is in the console image as a
  control-plane dependency; clone/push run in `console/launcher/git.mbt` with a console-side
  token (`LIMES_GIT_TOKEN` → `LIMES_GIT_TOKEN_FILE` → config-dir `git.token` → anonymous;
  `LIMES_GIT_USERNAME`, redaction, session-env filtering). One source mode per session
  (uploads, one repo, or a project); repo seed at `workspaces/<session>/` incl. `.git`
  (`.git` copied to the work copy and excluded from `workspace.diff`); `sources` Git row with
  `url`/`ref`/40-hex `commit`; `file_sessions.mode="repo"`. Projects are operator-authored
  `projects` rows (`prj_<24 hex>`) with `project_id` in the launch record and `project.md` on
  the human channel (not prompt-injected; no live shared checkout; delete removes only the
  row). `GET/HEAD …/export/patch` is the `limes-<id>.patch` attachment (404 only before the
  host writes `workspace.diff`; a finished no-change session returns 200 with an empty
  attachment); `POST …/push` is a person action (default branch `limes/<session>`, author
  `Limes <agent@localhost>`, message `limes: session <id>`, no force; 409 for no
  repo/running/missing work copy/no changes (no remote branch created)/remote failure;
  `git_push` audit). No PR/`gh`, SSH, force push, zip bundle or model push.
  **[ADR 0031](../docs/adr/0031-session-file-io-sources-workspace-artifacts.md).**
- **SQLite WAL `console.db` for the control-plane facts (Phase 1 + P1a/P1b schema v2/v3 +
  tool sedimentation v4, ADR 0032/ADR 0033).** `console/db` is the sixth console package
  (eighteen tracked interfaces) and the only package that calls SQLite, through
  `moonbit-community/sqlite3@0.2.5` (SQLite 3.49.1, native+wasm, Apache-2.0; transitive
  `moonbitlang/async`, declared 0.22.7 and resolved 0.22.11); it owns schema v1/v2/v3/v4,
  migrations and the one-time legacy importer. `console/db`
  has no C files or hand-written SQLite bindings; `ffi.mbt` is a thin helper over `@sqlite3`
  with only libc `chmod`/`rename` externs (`chmod` no-op on Windows), `prepare_next` for nested
  SQL, `Value` for nullable columns, `SELECT changes()` for changes, swallowed
  `Statement::finalize` errors and preserved SQLite error text. `console/core` audit and `console/launcher`
  launch/file/human-file/Git facts go through it; project rows are written by
  `console/server/projects.mbt` through it (`/api/projects`), and tool/build/grant/control-event
  rows by the `/mcp` and `/api/tool-proposals` handlers through it. The server writes no files
  directly (tool artifacts via `console/launcher/tools.mbt`).
  Schema v2 adds `human_files` and `artifacts.from = 'declared'`; schema v3 adds Git columns,
  `mode='repo'` and `projects`; schema v4 adds `tools`, `tool_builds`, `capability_grants` and
  append-only `control_events`; a v1/v2/v3 DB migrates on open (rows preserved), an older
  console refuses a newer DB, and the importer is unchanged. WAL requires a local POSIX filesystem and
  one writer, so the console is one replica and K8s is single-node in Phase 1; the DB and
  snapshots are on the console's own `limes-console-state` PVC, not the shared claim, while
  human-file bytes and (when the human claim is shared) `project.md` are on the human claim,
  repo seeds on the shared claim, and their rows in the DB. Session records, usage ledger, the
  human channel, repo seeds, remote branches, MCP registry/catalogs, config/keys (`git.token`)
  and tool artifact bytes under `<home>/tools/` stay files/secrets; tool/build/grant/control-
  event rows are in the DB; `human_files` rows and human-channel bytes and `tools/` files must
  be backed up/restored with the DB; `session.db`/`usage.db` are Phase 2 and Postgres for
  multi-node/HA is Phase 3 ([ADR 0032](../docs/adr/0032-sqlite-wal-control-plane-store.md),
  [ADR 0033](../docs/adr/0033-model-proposed-tool-sedimentation.md)).

## MoonBack findings (0.9.0)

These were verified against a real server over loopback, not just from the documentation. They
are historical notes from the port, when the Rust/Axum console still defined the contract; the
MoonBit adapter owns the current behaviour, and the golden transcripts pin the contract.

- **Middleware runs on unmatched paths.** `App::dispatch_request` picks
  `default_handler` when no route matches and wraps that with the app
  middleware chain, so "authenticate every `/api/*` before 404" is enforceable
  at the app level.
- **Wrong methods are not 405.** The router returns `None` for a known path
  with an unmatched method, which reaches the default 404. A route-guard
  middleware (after auth) restores the 405/Allow semantics the original Axum console
  exposed; the golden transcripts pin the exact headers and ordering.
- **Catch-all is `/*name` and is method-specific.** The server does not route
  `POST` to a catch-all; the guard handles non-GET shell requests.
- **Request bodies are buffered by default.** `req.body.text()/json()/binary()`
  read everything. The console uses `req.body.reader(no_buffer=true)` with a
  2 MiB raw bound (Axum's default) and then the field limits: `text` and
  `task` at 64 KiB, so the JSON envelope around an exactly-64 KiB string is
  accepted and 65537 bytes is 413, matching the original contract.
- **Port 0 works**, and `server.local_addr()` reports the chosen port. Startup
  lines are written and flushed explicitly so a container log sees the address
  before shutdown.
- **Graceful shutdown works**, but the installed MoonBit toolchain's global
  cancellation-signal handler did not deliver `SIGTERM` reliably on Linux
  (the process exited 143). `console/src/shutdown.c` is a tiny native shim
  that records SIGINT/SIGTERM and lets the MoonBit watcher cancel the serving
  task group; MoonBack then drains connections. The runtime signal handler is
  disabled for this process. Windows uses `SetConsoleCtrlHandler` in the same
  shim.
- **MoonBack's unstable static middleware was only the Phase 0 shortcut.** It
  percent-decodes and rejects traversal, but its 404/redirect/header details
  differ from Axum. The production adapter owns the resolver that matches the
  contract pinned by the golden transcripts.

## Known gaps / limits

- **Session file I/O is P0/P0.1/P1a/P1b plus ADR 0032 metadata, covered offline and in the CI
  Docker smoke, not live-recorded.** The file store, routes, upload streaming, previews,
  traversal, limits, audit rows, host-owned layout (`console.db` metadata +
  `files/<session>/artifacts/` snapshot blobs), explicit shell consent, K8s manifest shapes,
  P1a human files, the declared-manifest snapshot and P1b repository/Projects/patch/push are
  covered by console/UI package tests; the UI wire test covers the file controls, the consent
  lock, the composer attach flow, the declared label and the P1b New-form/Projects/git-source/
  patch/push flows; the Docker/CI-only `tests/console_container_tests.sh` has a files phase
  asserting the DB rows/blobs, the human file, the declared artifact, the bare-repo session,
  patch export, push and the project session/`project.md`. A live Docker/Podman/Kubernetes
  file run has not been recorded from this tree. **P2** adds the local-only host bridge
  (`bridge.mbt` + `start`/`down`; see [Local host bridge (P2)](#local-host-bridge-p2)); the
  bridge is local-only, copies in/out and is not a mount or live sync. Not in P0/P1a/P1b/P2:
  host mounts, live folder sync, arbitrary browser path access, a secret-include override,
  a bridge in K8s/remote (`host_bridge: null` there), Git via bridge, a zip bundle, model
  folder access, persisted grants/paths, PR creation/`gh`, SSH remotes, force push, live
  project checkouts, multi-repo/GitHub App flows (future), connectors (P3), mid-session
  source changes, rich/PDF previews, human-file delete/rename/overwrite, and automated
  pruning of sources/artifacts (retention prunes only `ephemeral/`). Session records under
  `sessions/<id>/` remain model-writable as before; the file facts and human files do not.
  Windows/Kiri `tools/limes-launcher` does not forward the file-limit env vars yet. See
  [docs/limitations.md](../docs/limitations.md).
- **The control-plane store is Phase 1 + P1a/P1b + tool sedimentation schema v2/v3/v4
  (`console.db`) only.** Session records and the usage ledger are still files
  (`session.db`/`usage.db` are Phase 2); Postgres and multi-node/HA are Phase 3, and K8s is
  single-node with one console replica (the optional toolhost's RWO `limes-console-state`
  mount is single-node too). WAL needs a local POSIX filesystem (no NFS/SMB/RWX; Windows/Kiri
  state root must be a WSL ext4/Kiri volume, not DrvFs). Legacy import is one-time,
  forward-only and renames consumed files `.imported`; schema migration is forward-only (a
  v1/v2/v3 DB migrates to v4 on open; an older console refuses a newer DB — keep a pre-upgrade
  backup to go back); backups of `console.db` (`.backup`/`VACUUM INTO`, or stop and copy DB +
  `-wal`/`-shm`) plus the human channel (`human/`, or the K8s human claim), repo seeds,
  snapshots, `tools/candidates/` + `tools/active/` and session records are the operator's job,
  and the DB/launch/audit/`human_files`/`projects`/tool history does not survive a
  namespace/PVC delete; pushed branches live in the remote and `git.token` is a separate
  secret. No automated DB pruning or inspect/backup command exists yet, and there is no
  human-file delete in P1a. MCP registry/catalogs, config/keys and tool artifact bytes stay
  files; tool rows are in the DB; no provider key, MCP secret or Git token enters the DB.
  `console/db` is a sixth package/eighteenth interface and calls SQLite through
  `moonbit-community/sqlite3@0.2.5` (SQLite 3.49.1, static link; tradeoffs in
  [docs/limitations.md](../docs/limitations.md)); the console image also carries `git`
  (size grows by that package), so the static console binary and image both grow. Phase 1
  model-proposed tools have no auto-deopt/executor routing/workspace tools/partial capability
  narrowing (the v0.19.1 **Proposals** view is the operator UI; there is no registry UI); the
  optional toolhost image is built locally, not released. See
  [docs/limitations.md](../docs/limitations.md).
- **Real-runtime coverage predates the containerized console.** The recorded real-runtime
  evidence is the earlier host-native AlmaLinux 9.9 / Kiri 0.3.3 control plane (non-root
  `setup`/`start`, root with default `1000:1000` and `0:0`, image HTTPS gateway smoke) and the
  Windows/Kiri console-container socket E2E. The containerized Linux bootstrap
  (`setup`/`start`/`down` plus the generalized socket launcher, soft stop and `down`) has unit
  tests with a fake runtime runner/Engine exchange and the Docker/CI-only
  `tests/console_container_tests.sh` smoke; it has not been recorded live on Docker/Podman
  from this tree yet. Not run: a real provider model over HTTPS (no key; a local HTTP mock
  was used), a desktop browser, real Docker/Podman/kubectl runtimes live, or the Kiri k3s
  channel. See [docs/limitations.md](../docs/limitations.md).
- **Root-console ownership is Linux-only and assumes the image user.** A root bootstrap runs
  the console container as `0:0` and chowns the writable directories as described above; a
  custom image whose gateway user is not `1000:1000` needs its audit ownership adjusted out
  of band. A non-root bootstrap runs the console container as the host uid:gid with the socket
  group and never chowns, so its uid (or Podman's `keep-id` mapping) must match what the
  container writes as.
- **`setup`/`start` browser opening is untested on a desktop.** Path containment, key
  selection, config/key permissions, token generation, the container argv/env/mounts and
  browser command selection have tests; the recorded AlmaLinux 9 run used `--no-open`. K8s
  stays the env-driven `serve` path.
- **Windows native and `.cmd`/`.bat` handling are implemented but not exercised** on this
  Linux host. The Windows path, `%APPDATA%`/`%USERPROFILE%`, browser and console-control
  branches are tested purely where possible; POSIX `0600`/`0700` modes are not enforced by
  the Windows branch.
- **Provider-key/user mapping on rootless Podman (`keep-id`) and non-1000 hosts is not
  proven.** Socket sessions run the agent as `LIMES_LAUNCHER_USER` (default `1000:1000`);
  Podman adds `--userns=keep-id`. A root console/bootstrap chowns the session, ephemeral and
  audit directories as described above; a non-root run does not, so the home, session state
  and human mounts must agree with the mapped uid. The AlmaLinux 9 Kiri runs used host user
  1000; a non-1000 host user, Podman `keep-id`, and the Linux bootstrap's root/non-root user
  paths are unit-tested but not live-verified.
- **The black-box contract harness runs in golden mode.** 43 cases with fake runtimes compare
  the MoonBit binary against `console/tests/golden/`; CI and release run it alongside the
  loopback smoke, but neither is in `just check`. Runtime-protocol differences are advisory
  unless `--strict-runtime-protocol`; Unix-only cases skip on non-POSIX. New or intentionally
  changed cases are recorded from the candidate with `--record-golden` (explicit case
  selection, manifest `recordedFrom` provenance; [ADR 0024](../docs/adr/0024-candidate-recorded-goldens.md));
  oracle modes remain for an externally supplied Rust console binary.
- **Installers and signed binaries are out of scope.** The console is built from source or
  shipped as a container image; no host installer or signed binary is produced.

See [docs/limitations.md](../docs/limitations.md) for the tree-wide list, and
[docs/local-first.md](../docs/local-first.md) for the operator-facing version.
