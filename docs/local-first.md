# Local-first console

The Limes console is the MoonBit control plane and browser UI: it reads the sessions on a machine, serves the static UI, and starts sessions through a
launcher. It is **single-person** — one shared bearer token (`LIMES_CONSOLE_TOKEN`) authenticates every `/api/*` request, and
`LIMES_PERSON_LABEL` (default `person`) labels the person on owner, audit and gateway-ledger fields. Since v0.21.0 ([ADR
0035](adr/0035-person-console-registries-and-toolhost.md)) the console owns the person-managed **Providers**, **MCP servers**, **Skills** and
**Toolhost** registries in `console.db` schema v7 (v7 adds the ADR 0037 Phase 4 outbox for two derived projections: MCP catalogs and tool active dirs), plus a console-owned secret store; it leases a provider or MCP credential only to a session
gateway, and the value never enters the agent environment, argv, DB, audit or logs.

Since 2026-12-20 the console server **always runs in a container** ([ADR 0030](adr/0030-containerized-console-and-socket-launcher.md)). "Local-first"
means the host entry that starts that container and checks its images and socket boundary, not a console process on the host. **Linux** uses the
native `limes-console setup`/`start`/`down` bootstrap documented on this page; **Windows/Kiri** and **macOS (Docker Desktop/OrbStack/Colima)** use
[tools/limes-launcher](../tools/limes-launcher/README.md) (`up`/`down`/`status`), which starts the same `limes-console:dev` container with the same
network, mounts, env knobs and P2 bridge ([Windows/Kiri](kiri-local.md), [macOS](../tools/limes-launcher/README.md#macos-docker-desktop-orbstack-colima)):

```sh
limes-console setup    # probe runtime/socket, check/pull session+console images, check toolhost image, write config.json, create secrets/
limes-console start    # start the limes-console container, print URL + token once, open browser, block
limes-console down     # stop the bridge, remove the owned console and limes-toolhost containers
```

The container runs `limes-console serve` with `LIMES_LAUNCHER=socket` and creates single-host sessions through the Docker-compatible Engine API over a
Unix socket. Windows/Kiri and macOS use [tools/limes-launcher](../tools/limes-launcher/README.md) for the same shape; Kubernetes runs the same
`limes-console:dev` image as a Deployment with `LIMES_LAUNCHER=k8s`
([deploying](deploy.md#the-console-optional)). `serve` remains the in-container, environment-driven entry. See
[console/README.md](../console/README.md) for the API/launcher contract, [deploying](deploy.md) for deployment shapes, and [ADR
0010](adr/0010-moonbit-console.md) / [ADR 0030](adr/0030-containerized-console-and-socket-launcher.md) for the decisions.

**On this page.** [What runs where](#what-runs-where) · [Build from source](#build-from-source) · [Quick start](#quick-start) · [Person-managed
registries and secrets](#person-managed-registries-and-secrets) · [Commands and flags](#commands-and-flags) ([`setup`](#setup), [`start`](#start),
[`down`](#down), [`bridge`](#bridge)) · [What `setup` does](#what-setup-does) · [What `start` does](#what-start-does) · [What the console container
gets](#what-the-console-container-gets) · [config.json, the secret store and git.token](#configjson-the-secret-store-and-gittoken) · [Sessions: the
socket launcher](#sessions-the-socket-launcher) · [Files and outputs](#files-and-outputs)
— [attach](#attach-files-to-a-new-session), [repository sources](#repository-sources-git-p1b), [Projects](#projects),
[export/push](#export-a-patch-and-push-a-branch), [local host bridge (P2)](#the-local-host-bridge-p2-open-a-folder--save-to-folder), [attach
flow](#attach-flow), [human files](#human-files-in-a-running-session-humanfiles), [declared
artifacts](#outputs-declared-artifacts-and-keep-as-output-pin), [session views](#session-views-sources-workspace-outputs-diff),
[limits](#limits-and-environment), [API routes](#api-routes), [storage/retention](#storage-layout-retention-and-deletion), [Kubernetes and
`/api/host`](#kubernetes-and-get-apihost), [not in P0–P2](#what-is-not-in-p0p1ap1bp2) · [Console state store](#console-state-store-sqlite-wal) —
[filesystem/replica](#filesystem-and-replica-requirements), [legacy import](#legacy-files-imported-once-then-imported),
[backup/restore](#backup-and-restore), [DB troubleshooting](#troubleshooting-consoledb) · [Tools: Wasm tool artifacts](#tools-wasm-tool-artifacts) —
[build](#1-build-the-images-and-the-tool), [model-proposed](#2-model-proposed-tools-phase-1-adr-0033),
[toolhost](#3-toolhost-managed-local-container), [MCP servers](#4-person-managed-mcp-servers-and-manual-artifacts),
[hot-add](#5-hot-add-and-reuse) · [`serve` / env console](#serve-and-the-environment-driven-console) ·
[Legacy](#legacy-host-cli-launcher-and-host-run-serve) · [Data and stopping](#data-sessions-and-stopping) · [Security notes](#security-notes) ·
[Runtime profiles](#runtime-profiles-and-notes) · [Testing](#testing-the-console) · [Troubleshooting](#troubleshooting) · [What this page does not
cover](#what-this-page-does-not-cover) · [Related](#related)

## What runs where

The host entry bootstraps the console container and never serves; the container (`limes-console:dev`, `serve` with `LIMES_LAUNCHER=socket` on
`limes-console-net`, `/state` rw, `/config` ro, `/config/secrets` rw, socket ro, one shared token, no TLS) owns the session file store, `console.db`,
the secret store, imported skills and the managed local `limes-toolhost` container; session containers are the agent (no provider key; `/skills`
read-only) + gateway (`/audit` rw only). Detail:
[architecture](architecture.md#where-things-run-the-console-container-and-the-launcher-seam).

## Build from source

There are no installers and no signed host binaries; build from the checkout with `just` (the only build front end):

```sh
just moon-console        # build/console/limes-console (native host bootstrap; just console)
just image               # limes:dev, the session/runtime image
just console-image       # limes-console:dev, the local slim console image (no kubectl)
just image-toolhost      # optional: limes-toolhost:dev, only for Wasm tools (no container without it)
just console-image-k8s   # optional: limes-console-k8s:dev, the Kubernetes console image (+ kubectl)
just ui                  # build/ui, needed only to build the console image / a host UI
```

`just moon-console` needs MoonBit (native) and a C linker; it builds the host binary that only bootstraps the container and answers `help`/`version`,
while `just moon-console-musl` builds the static Linux binary the images copy (`scripts/mooncc`). `just image` needs podman (or `PODMAN=docker`) and
its musl builds; `just console-image` serves its baked-in UI at `/ui`. A host UI directory is optional for `start` (`setup` records `/ui` when none is
found); `--ui-dist`/`LIMES_UI_DIST` still select/validate one (e.g. for legacy host-run `serve`). Package tests run in `just moon-test`, the source
gate (`scripts/check-console-security.sh`) in `just check`, `just moon-check` type-checks, and `just moon-console-smoke` is a loopback smoke; `just
console-container-test` (`tests/console_container_tests.sh`, Docker/CI-only) is not in `just check`.

## Quick start

```sh
just moon-console
just image                                          # if limes:dev does not exist yet
just console-image                                  # if limes-console:dev does not exist yet
just image-toolhost                                 # optional: only for Wasm tools (no container without it)

./build/console/limes-console setup   # probe kiri -> docker -> podman, resolve socket, check images, create config + secrets/
./build/console/limes-console start   # start the console container, print URL + token, open the browser
```

`setup` picks the runtime, socket and session/console images, checks whether the toolhost image exists (it never pulls it and a missing image is
only a warning), creates the config directory and its `0700` `secrets/` store, writes `config.json`, and prints a summary plus the next command. It
**never asks for or writes a provider key**: after `start`, paste the token into the page and add providers, MCP servers, skills and secrets in the
**Providers**, **MCP**, **Skills**, **Toolhost**, **Secrets** and **Retention** views. `start` re-checks config/runtime/socket/images, creates or reuses `limes-console-net`,
starts the container with its mounts, waits for `GET /api/health`, prints the URL and a fresh token once, opens the browser and blocks. The managed
`limes-toolhost` container is **optional and lazy**: with no active Wasm tool, `start` starts no toolhost container and the **Toolhost** view reports
`stopped`; it starts on demand when a tool is activated or when you press **Start** (`POST /api/toolhost/start`), and a missing image is a soft
`failed` with a build hint while the console keeps running. If a toolhost was already started, `start` reuses it; `down` removes it. `limes-console-net` is reused only when it carries the `limes/console-network=limes-launcher`
label; a same-named network without it is refused. Ctrl-C/`SIGTERM` stops and removes the container it started; `--detach` prints the
URL/token and returns without opening the browser (remove with `down`). The token is not saved: a later `start` prints a new one and the old one
stops working; `--no-open`/`LIMES_NO_BROWSER=1` skip the browser. With `build/console` on `PATH`, the commands are `limes-console setup|start|down`.

## Person-managed registries and secrets

The console is the source of truth for what sessions may use. Nothing here needs a host file edit or a console restart; every change is a
person action recorded in `console_audit` and takes effect for subsequent leases/catalogs (existing sessions pick up catalog changes on their next
MCP-touching request). The browser views — **Providers**, **MCP**, **Skills**, **Toolhost**, **Secrets**, **Retention** — live in the sidebar beside **Tools** and **Proposals**, and the session detail carries the per-session provider read/set/clear control; the same operations are plain JSON APIs under the person bearer token.

- **Providers** (`Providers` view; `GET/POST /api/providers`, `PUT/DELETE /api/providers/{name}`, `POST /api/providers/{name}/default`,
  `GET,PUT /api/sessions/{id}/provider`). A provider is `{name, base_url, style?, api_tags?, anthropic_version?}` plus a credential. The first enabled
  provider becomes the default when none is set; a create may pass `make_default: true`, and a session may choose its provider before launch (`POST /api/sessions` with an optional `provider`, or the **Provider** select in the New form — the console writes the override before starting the session), then read, override or clear it for its gateway. Only **enabled** providers are offered as
  session overrides; `PUT /api/sessions/{id}/provider` refuses a disabled provider (`409`), a session's override is cleared when its provider is disabled or deleted, and `GET` reports `null` for an
  override that names a disabled provider (the session then follows the default). `PUT /api/providers/{name}` is a partial update: omitted fields (including `base_url`) keep their value.
  Credentials are **write-only**: the form sends `credential: {label?, value}` (or you reference an existing `credential_ref: "sec_…"`); the API only ever answers `has_credential`. The secret
  value lives in the console secret store, never in `console.db`. A provider may be saved without a credential, but a session cannot lease it until a key is added (the lease fails clearly and the card
  shows `API key: not set`).
- **MCP servers** (`MCP` view; `GET/POST /api/mcp-servers`, `PUT/DELETE /api/mcp-servers/{name}`). A server stores `{name, url, auth_header?,
  tools?, artifact?, credential?|credential_ref?, sessions?, enabled?}`. `tools` may be **empty** (`tools: []`): the person can store a server
  before supplying its tool list, then click **Discover tools** on its card (`POST /api/mcp-servers/{name}/discover`) to probe the saved server (`initialize` → `notifications/initialized` → `tools/list`, JSON or SSE, following `nextCursor` pages) and save the discovered list; adding/editing a server still makes no network probe. Discovery uses the stored URL/auth/secret, is bounded (10 s/request, 4 MiB/response, 20 pages, 256 tools), leaves the stored tools untouched on failure (400 missing credential, 404 unknown, 409 concurrent URL/auth/credential change, 502 upstream/protocol, 500 credential-read/DB/save), refreshes catalogs and audits `mcp_server_update` (`ok` true/false). `sessions` is `null`
  or empty for all sessions, or an explicit allowlist. Names `limes_control` and `limes_tool_*` are reserved. Reserved names, URL/tool/artifact
  validation and the allowlist are enforced at the API; the **MCP** form also has an optional **Artifact JSON** field for that metadata. Two enabled servers may not claim the same `artifact.name`
  (the create/update answers `409` instead of saving a row that would be missing from `/api/tools`, catalogs and leases); a blank artifact box on edit sends `null` to clear it.
  A non-empty `auth_header` needs a credential to lease: leave the header blank for a public server, or add a token. `GET /api/tools` remains the read-only artifact view (`mcp_servers` rows with
  `artifact` metadata); DB-proposed tools stay on `/api/tool-proposals`.
- **Secrets** (`Secrets` view and `GET/POST /api/secrets`, `DELETE /api/secrets/{id}`; entered inline in the provider/MCP forms, or directly; an inline write is audited as `secret_set` with target detail). Values are written
  to `<secrets_dir>/<sec_<24hex>>` (`0600`; directory `0700`) and never returned; `GET` shows metadata + a SHA-256 fingerprint plus `available`/`problem` for the value file. The value files are owned solely by `console/durable/secrets.mbt` (wave 5: read/health plus write/delete; writes only from this person-authenticated API, reads only through core's `SecretReadPort` for leases/discovery; never DB/audit/logs/argv/catalog/errors). A DB row can outlive its file (DB-only restore or a deleted file): the Secrets card says `value file: missing`, provider/MCP cards say `set (value file missing)` (via `credential_health`), and leases/discovery refuse it through the shared core read validation (id shape, no symlink, regular file; the read/health file I/O is `console/durable/secrets.mbt` behind core's `SecretReadPort`) — no secret value in the error, and the stable missing/symlink/non-regular/no-dir errors omit the secret-file path (some underlying `x/fs` read errors may include the operation path and directory-setup errors quote `<secrets_dir>`). Deleting a secret
  referenced by a provider or MCP server is refused (`409`). Rotating a credential does not delete the old secret automatically.
- **Skills** (`Skills` view; `GET /api/skills`, `POST /api/skills/import`, `PUT /api/skills/{name}`, `DELETE /api/skills/{name}`). Import clones one Git repository
  (`https://`, `http://` or `file://`; the console's Git token rules apply) and validates skill directories (`SKILL.md` frontmatter with
  `name`/`description`) at the repository root and under `skills/*/`. Bytes are host-owned under `<home>/skills/<name>/`; the DB stores name,
  description, source URL/ref, resolved commit and a manifest digest; `name` selects one skill by its frontmatter name when a repo holds several. A re-import replaces the same name and re-enables it; the card's **Update** action prefills the import form for that skill. **Disable/Enable** (`PUT {enabled}`) moves the bytes to/from the hidden `.disabled-<name>` directory the host scan skips — a disabled skill stays stored but is not mounted into sessions; enabling moves them back. Multi-skill import rolls back every earlier skill if a later placement/DB write fails; delete stages the directories hidden, deletes the row, restores them on DB failure and removes the staged bytes after success. Limits:
  safe lowercase names ≤64 bytes, ≤4 MiB/file, ≤16 MiB/skill, ≤256 files/skill, no symlinks. Local/socket sessions mount `<home>/skills`
  read-only at `/skills`; the host still indexes it once per run into `<session>/skills/index.json` and only points the prompt at that index.
- **Toolhost** (`Toolhost` view; `GET /api/toolhost`, `POST /api/toolhost/start|stop|restart`). **Optional and lazy**: no Wasm tool → no
  container. Locally the console's socket launcher manages one container named `limes-toolhost` on `limes-console-net` from `LIMES_TOOLHOST_IMAGE`
  (default `limes-toolhost:dev`; released as `ghcr.io/xudaotutou/limes-toolhost`), mounting `<host_home>/tools/active` read-only at `/tools` and
  `<host_home>/tools/state` read-write at `/state` with `LIMES_TOOLHOST_STATE=/state/idempotency.json` (durable started/finished idempotency
  facts; it runs as `LIMES_LAUNCHER_USER`, rootless Podman keep-id), running `serve --tools-dir /tools --listen 0.0.0.0:19876`. On startup it starts only when `<home>/tools/active/` has at least one active tool;
  otherwise it reports `stopped` (or refreshes an already-running owned container) and starts no new container. Activating a tool (auto or person
  grant) starts it on demand; `POST /api/toolhost/start` starts it explicitly. Status is `running`/`stopped`/`failed`/`unsupported`/`external` with
  a `detail` sentence; a start/restart against a missing image (or startup with active tools) returns/warns `failed` with a build hint while
  `GET /api/toolhost` reflects the live container state (`stopped` when absent). Starting reuses a running owned container only when its image,
  network and durable-state bind/env/user match the requested ones; otherwise it is replaced (a pre-durable container from before the upgrade is
  replaced automatically), while a foreign same-name container is refused and left untouched. `LIMES_TOOLHOST_URL` is only an external override (mode `external`); K8s management
  reports `unsupported` this iteration.

**Secrets and keys are never in the DB, audit, catalogs, logs, argv or a session.** The console secret store is outside `$LIMES_HOME` (local
`/config/secrets`; a hand-run `serve` defaults to the sibling `<home>.secrets`), mounted read-write into the console container only; a launched agent never mounts it. Only `console/launcher`,
`console/src`, `console/core/provider.mbt`/`mcp.mbt` and `console/server/mcp_internal.mbt`/`registries.mbt` may name a secret; the sole
production value reader/writer is `console/durable/secrets.mbt` (wave 5: read/health + write/delete; writes only from the
person-authenticated registry API, reads only through core's `SecretReadPort`/person-triggered discovery; it names no provider-key
field and never puts a secret value in an error — the stable missing/invalid-id/symlink/non-regular/no-dir errors omit the
secret-file path, while some underlying `x/fs` errors may include the operation path and secret-directory setup errors quote
`<secrets_dir>`). `scripts/check-console-security.sh`
is the gate; it scans both `@fs.` and `@afs.` writes and allows durable writes only in
`console/durable/{retention,mcp_catalog,secrets,tools}.mbt` beyond launcher/session/src/db. Back up `console.db` and the secret store
together (see [Backup and restore](#backup-and-restore)).

## Commands and flags

The command surface is defined in [`console/src/cli.mbt`](../console/src/cli.mbt); its `--help` output is the contract. Parsing is strict: unknown
commands or options, missing values, and extra arguments are usage errors on stderr with exit status 2.

```text
usage: limes-console [COMMAND] [OPTIONS]

With no command (or `serve`), run the console from LIMES_* environment variables (the
in-container and K8s mode; this is the console image entrypoint). `setup`, `start`, `down`
and `bridge` are the Linux host entry that configures and runs the `limes-console` container
and its local-only host bridge. The console is single-person: LIMES_PERSON_LABEL (default
person) labels the one authenticated principal, and providers, MCP servers, secrets, skills
and the toolhost are configured in the console.

commands:
  (none), serve      run from the environment (default); requires LIMES_CONSOLE_TOKEN
  setup              detect a runtime and socket, check/pull the session and console images,
                     create the config dir and 0700 secrets store, write config.json
  start              start the limes-console container, wait for /api/health, print URL/token,
                     open the browser and block (or --detach); also starts the local host bridge
  down               stop the local host bridge, stop/remove the owned limes-console container
                     and best-effort stop the owned limes-toolhost container (session
                     containers and state stay)
  bridge             run the local-only host bridge for folder snapshot and save-to-folder
                     (normally started by `start`)
  version            print the version (also --version)
  help [COMMAND]     this help (also --help, -h; COMMAND is serve, setup, start, down or bridge)
```

Value flags accept `--flag value` or `--flag=value`; boolean flags reject a value. The general help also lists the `serve` environment and the
configuration rules; `limes-console help setup` / `help start` / `help down` / `help serve` print the per-command contract.

### `setup`

```sh
limes-console setup [--runtime kiri|docker|podman] [--image IMG]
                    [--console-image IMG] [--socket PATH] [--ui-dist DIR]
                    [--listen ADDR] [--config-dir DIR] [--no-pull]
```

| flag | default | meaning |
|---|---|---|
| `--runtime kiri\|docker\|podman` | auto-detect, in the order kiri, docker, podman | Select the runtime profile; the command is looked up on `PATH` or beside the console binary. An explicit `--runtime` **never falls back**. Kiri on Linux also needs a socket (below). |
| `--image IMG` | `limes:dev` | Session/runtime image the launcher runs. |
| `--console-image IMG` | `limes-console:dev` | Console container image `start` runs. |
| `--socket PATH` | resolved (below) | Docker-compatible Engine API socket. Wins over `LIMES_CONSOLE_SOCKET` and the runtime default. |
| `--ui-dist DIR` | optional; image `/ui` when none is found | Host UI directory recorded in `config.json`; explicit values are validated and never silently fall back. |
| `--listen ADDR` | `127.0.0.1:18991` | Host listener address for the published console port; parsed as `IP:port`. Only the port is published, on `127.0.0.1`. |
| `--config-dir DIR` | `LIMES_CONSOLE_CONFIG_DIR` or the platform default | Directory that receives `config.json` and its `0700` `secrets/` store. |
| `--no-pull` | off | Do not pull a missing image; fail and suggest `just image` / `just console-image`. |
| `--help`, `-h` | — | Show setup help. |

Setup environment:

| variable | meaning |
|---|---|
| `LIMES_HOME` | Console state home, default `~/.limes` (`<WSL home>/.limes` on Windows/Kiri, resolved on ext4; macOS console state is the `limes-console-state` Docker volume and `~/.limes` is only host bridge state). Must not contain the config dir; Linux `start` refuses `$HOME` itself, `/`, `/root` and `/tmp`; `up` refuses DrvFs state and unsafe WSL roots. |
| `LIMES_UI_DIST` | Host UI directory fallback when `--ui-dist` is absent (optional). |
| `LIMES_CONSOLE_CONFIG_DIR` | Config-directory override when `--config-dir` is absent. |
| `LIMES_CONSOLE_SOCKET` | Runtime socket fallback when `--socket` is absent. |
| `LIMES_TOOLHOST_IMAGE` | Toolhost image checked for presence (default `limes-toolhost:dev`); never pulled and not fatal if missing. |

`LIMES_API_KEY` is not read by `setup` any more: there is no `provider.key` step. It remains only as the legacy console-less Compose/manual-gateway
key (see [One session with Compose](../README.md#one-session-with-compose)).

### Socket resolution

`setup` resolves the container runtime's Docker-compatible socket in this order:

1. `--socket PATH`;
2. `LIMES_CONSOLE_SOCKET`;
3. the runtime default: Docker `/var/run/docker.sock`; Podman `$XDG_RUNTIME_DIR/podman/podman.sock` when `XDG_RUNTIME_DIR` is set, else
  `/run/podman/podman.sock` (root also `/run/podman/podman.sock`);
4. Kiri has no fixed default: auto-detection **skips Kiri** when no socket is given, and an explicit `--runtime kiri` errors telling you to pass
  `--socket`/`LIMES_CONSOLE_SOCKET` (or use Docker/Podman). On Windows/Kiri, `tools/limes-launcher` discovers the WSL socket itself.

### `start`

```sh
limes-console start [--config-dir DIR] [--no-open] [--detach]
```

| flag | default | meaning |
|---|---|---|
| `--config-dir DIR` | `LIMES_CONSOLE_CONFIG_DIR` or the platform default | Config directory written by `setup`. |
| `--no-open` | off | Do not open the browser (also `LIMES_NO_BROWSER=1`, or `true`/`yes`/`on`). |
| `--detach` | off | Return after printing the URL and token; the container keeps running until `down`. |
| `--help`, `-h` | — | Show start help. |

`start` takes no runtime/image/socket flags (from `config.json`) and generates its own console token. It forwards safe person/limit settings, mounts
the config dir (`/config` read-only) and its secret store (`/config/secrets` read-write), and lets the console manage the local `limes-toolhost`
container. The **audit file is fixed** at `/state/audit/usage.jsonl` (a host `LIMES_AUDIT_FILE` is ignored; hand-run `serve`, legacy host-CLI and
K8s honour their own). **Host bridge (P2):** `start` launches the local bridge before the container and forwards
`LIMES_HOST_BRIDGE_URL`/`_TOKEN` only when it came up (a failure only warns; `host_bridge: null`); `LIMES_HOST_BRIDGE_PICKER` and
`LIMES_HOST_BRIDGE_MAX_*` are read by the bridge child, and `--listen`/`--allow-origin`/ `--state-file` are supplied by `start`. Bridge lifecycle:
[What `start` does](#what-start-does) step 4 and [Operations: Local host bridge](operations.md#local-host-bridge). The bridge is **local-only**.

| variable | effect on `start` |
|---|---|
| `LIMES_HOME` | State home mounted at `/state`; the config dir must stay outside it. Linux `start` refuses `$HOME` itself, `/`, `/root` and `/tmp`; keep the default `~/.limes` or a dedicated directory (the config/home overlap rules still apply). |
| `LIMES_NO_BROWSER` | `1`/`true`/`yes`/`on` skips opening the browser. |
| `LIMES_CONSOLE_SOCKET` | Runtime socket when `config.json` has none (an older v1 file); Kiri needs it. |
| `LIMES_LAUNCHER_USER` | Agent user inside sessions (default: `1000:1000` as root, else the host uid:gid). |
| `LIMES_LAUNCHER_SELINUX` | `auto\|on\|off`; resolved on the host and passed as `on`/`off` to the console. |
| `LIMES_LAUNCHER_API_BASE` / `LIMES_LAUNCHER_API_STYLE` | Optional provider base and wire style passed to launched sessions. |
| `LIMES_PERSON_LABEL` | Person label forwarded to the console container when set (default `person`). |
| `LIMES_CONSOLE_SECRETS_DIR` | Always set to `/config/secrets` in the console container; on the host, `<config>/secrets` is mounted there read-write. |
| `LIMES_TOOLHOST_IMAGE` | Toolhost image for the managed local container (default `limes-toolhost:dev`; a published tag such as `ghcr.io/xudaotutou/limes-toolhost:0.21.2` works too). |
| `LIMES_TOOLHOST_URL` | Optional external toolhost base URL override (the console reports mode `external` and never starts a container). |
| `LIMES_MAX_SESSIONS_PER_OWNER` | Per-person session quota, forwarded to the console container. |
| `LIMES_MAX_SPEND_USD_PER_OWNER` | Per-person spend quota, forwarded to the console container. |
| `LIMES_RETENTION_DAYS` | Retention window, forwarded to the console container. |
| `LIMES_MAX_UPLOAD_BYTES`, `LIMES_MAX_SESSION_SOURCE_BYTES`, `LIMES_MAX_SOURCES`, `LIMES_MAX_ARTIFACT_BYTES`, `LIMES_MAX_ARTIFACTS`, `LIMES_UPLOAD_TTL_SECONDS`, `LIMES_MAX_PREVIEW_BYTES`, `LIMES_MAX_TREE_ENTRIES`, `LIMES_MAX_TREE_DEPTH` | File-I/O limits, forwarded to the console container when set (see [Files and outputs](#files-and-outputs)). |
| `LIMES_HOST_BRIDGE_PICKER` | Optional host-owned picker command for the local host bridge (also `--picker` on `bridge`); when unset Linux auto-detects `zenity`/`kdialog`. Read by the bridge child, not passed to the console container. |
| `LIMES_HOST_BRIDGE_MAX_FILES`, `LIMES_HOST_BRIDGE_MAX_BYTES`, `LIMES_HOST_BRIDGE_MAX_FILE_BYTES` | Optional bridge snapshot limits (defaults 200 / 128 MiB / 32 MiB); read by the bridge child. |

`LIMES_AUDIT_FILE` is **not** forwarded by `start`: the container always gets `/state/audit/usage.jsonl`; use `serve` or the legacy host-CLI launcher
for another path.

### `down`

```sh
limes-console down [--config-dir DIR]
```

Reads `config.json` and stops/removes the `limes-console` container **only when all three ownership labels match** (`app.kubernetes.io/name=limes`,
`limes/console-role=console`, `limes/console-managed-by=limes-console`); a same-named foreign container is refused untouched, and an absent container
is a success. It also stops the local host bridge recorded in `<home>/host-bridge.json` (best-effort; runs even when the container is already absent,
never fails because the bridge is gone): SIGTERM, a short wait, then SIGKILL; the state file is removed only once the process is gone. If the bridge
survives SIGKILL, `down` warns and keeps the state file (the container removal still proceeds) so the process can be inspected or stopped manually.
It then **best-effort removes the owned `limes-toolhost` container** (only when its
labels `app.kubernetes.io/name=limes`, `limes/console-role=toolhost`, `limes/console-managed-by=limes-console` match; a foreign same-name container
is never touched). Session containers and state files are left alone. There is no `status` subcommand on Linux; the Windows/Kiri launcher has one.

### `bridge`

```sh
limes-console bridge [--listen ADDR] [--allow-origin URL[,URL...]] [--picker CMD]
                     [--state-file FILE]
```

The local-only loopback host bridge (P2, [ADR 0034](adr/0034-local-host-bridge.md)). `start` launches it for you; run it directly only for diagnosis
or tests. It binds `127.0.0.1:<port>` (default `127.0.0.1:0`, ephemeral), requires `LIMES_HOST_BRIDGE_TOKEN` in the environment (64 lower-case hex;
exit 2 if missing/invalid; never printed or in argv), and optionally writes a `0600` atomic state file `{pid,url,origins,started_at}` (`--state-file`,
removed on clean SIGTERM). `--allow-origin` lists allowed CORS origins (default: `http://127.0.0.1:<port>` and `http://localhost:<port>`); `--picker CMD` overrides
`LIMES_HOST_BRIDGE_PICKER`; `--listen` accepts `127.0.0.1` only. It prints `limes-host-bridge listening on http://127.0.0.1:<port>` (no token) and
serves [ADR 0034 §2](adr/0034-local-host-bridge.md#2-browser--bridge-protocol-v1) (`/health`, `/grants`, `/grants/{id}`, `/grants/{id}/files`,
`/grants/{id}/plan`). It never reads `console.db`, the console token or the provider key.

### `serve`, `version`, `help`

```sh
limes-console            # same as serve
limes-console serve      # env-driven; takes no arguments; the console image entrypoint
limes-console version    # "limes-console 0.1.0"; also --version
limes-console --help     # general help; also -h and "help"
limes-console help setup # per-command help: serve, setup, start, down or bridge
```

`serve` is the in-container deployment mode: the console image and Kubernetes start it with environment variables and no arguments. `serve --help` is
accepted; any other argument is a usage error. `help` takes at most one command name; an unknown topic is a usage error. The console binary's version
is `cli_version` in `console/src/cli.mbt`; it is not the Limes release version.

## What `setup` does

1. **Resolve the layout.** Home is `LIMES_HOME`, else `~/.limes` (Windows/Kiri: `<WSL home>/.limes`; macOS: a Docker volume, not a host path); config dir is `--config-dir`, else
  `LIMES_CONSOLE_CONFIG_DIR`, else `$HOME/.config/limes` (Windows `%APPDATA%\limes`, falling back to `%USERPROFILE%\.config\limes`). Paths resolve
  against the nearest existing ancestor with `realpath` plus lexical normalization. The config dir must not be the home or inside it, and the home
  must not be inside the config dir; the error names the failed rule.
2. **Probe the runtime and socket.** Auto-detection tries `kiri`, `docker`, `podman`; one probe is bounded at 10 s and runs `<cmd> version`, `<cmd>
  info` (Kiri falls back to `kiri engine status`) and `<cmd> image inspect`; an explicit `--runtime` never falls back, and a missing executable/failed
  version/unready engine names the runtime and command. Socket resolution: [Socket resolution](#socket-resolution). The probe never reads or logs the
  provider key.
3. **Check or pull both images** (`--image` default `limes:dev`, `--console-image` default `limes-console:dev`): a missing image is pulled under a
  separate **5-minute** bound unless `--no-pull`; a still-missing image fails naming it and pointing at `just image` / `just console-image`; with
  `--no-pull` it fails without pulling.
4. **Record the UI (optional).** Explicit `--ui-dist`, else `LIMES_UI_DIST` (must be a directory with `index.html`, never fall back), else in order
  `build/ui`, `<exe-dir>/ui`, `<exe-dir>/../share/limes/ui`, `<exe-dir>/../ui`; if none, records `/ui`.
5. **Check the toolhost image (optional).** `LIMES_TOOLHOST_IMAGE` (default `limes-toolhost:dev`) is inspected for presence only; it is never pulled
  and a missing image does not fail `setup` — the summary warns with `build with just image-toolhost` and `start` still succeeds (no toolhost runs
  without active tools; if a tool is activated or Start is pressed and the image is missing, the console reports `failed` with a hint).
6. **Create the config directory and secret store.** Config dir created `0700` if absent (existing mode not tightened); `<config>/secrets` created
  and enforced `0700`. No provider key is read, written or printed.
7. **Write `config.json`.** Written atomically `0600`; auth, quotas and limits stay environment-driven. The summary names runtime/version, both
  images (and whether pulled), toolhost image (and whether present), socket, command, UI path, home, config dir and secret store, ending
  `next: run limes-console start, then configure providers, MCP servers, secrets and skills in the console`:

   ```text
   limes-console setup: wrote /home/you/.config/limes/config.json

     runtime:    docker 27.3.1
     image:      limes:dev
     console:    limes-console:dev
     toolhost:   limes-toolhost:dev
     socket:     /var/run/docker.sock
     command:    /usr/bin/docker
     ui_dist:    /ui
     home:       /home/you/.limes
     config dir: /home/you/.config/limes
     secrets:    /home/you/.config/limes/secrets (0700)

   next: run `limes-console start`, then configure providers, MCP servers, secrets and skills in the console
   ```

## What `start` does

1. **Read the config and preflight.** Missing `config.json` is a clear "run setup first" error. The config dir must be outside the home; on Linux the
  state home itself must not be `$HOME`, `/`, `/root` or `/tmp` (use the default `~/.limes` or another dedicated directory); `<config>/secrets`
  is ensured `0700`. Config, runtime, both images and the socket are checked with no fallback and **no pull**: a missing image points at
  `just image`/`just console-image`, a missing socket names the runtime and `setup --socket`, a missing UI directory does not fail (the image serves
  `/ui`), and only the configured runtime's command is used. **No provider key is required or read**; a missing toolhost image does not fail `start`.
2. **Generate the tokens.** A fresh 32-byte console token (64 lower-case hex), a fresh `LIMES_MCP_INTERNAL_TOKEN` and (P2) a fresh 64-hex
  **host-bridge token**. The console token is printed once and never saved to disk/URL/audit (`console.db`)/UI; it is passed in the container env. The
  bridge token is never printed or persisted; it goes only to the bridge child and, when it started, the container. Piped stdout holds the console token
  — treat it like a credential.
3. **Ensure the network.** `limes-console-net` is created if absent with the label `limes/console-network=limes-launcher`; an existing network is
  reused only when it carries that label. A same-named network with a missing or different label is foreign and refused untouched (naming the label),
  before any container is created. The console joins as `limes-console` and every session pair joins the same network.
4. **Start the local host bridge (P2).** Before the container, `start` stops any bridge recorded in `<home>/host-bridge.json` (SIGTERM, then SIGKILL
  after a short wait; the state file is removed only when the process is gone). A previous bridge that survives SIGKILL keeps its state file and
  prevents a replacement bridge from starting (the warning continues without bridge env); `start` then launches `limes-console bridge` detached with
  the fresh token and origins and waits up to 5 s for the state file and `/health`; failure warns and continues without bridge env
  (`host_bridge: null`), and a failed container start stops the bridge it just started. Details:
  [P2](#the-local-host-bridge-p2-open-a-folder--save-to-folder).
5. **Run the console container.** An existing `limes-console` with all three labels is replaced first; a same-named container with other labels is
  foreign and refused untouched. It runs through the runtime CLI as `run -d --name limes-console --label … --network limes-console-net --network-alias
  limes-console -p 127.0.0.1:<port>:18991 --user …` with the mounts and environment below; the image is `config.console_image`. The console server
  starts the managed `limes-toolhost` container only when active tools exist (idempotently; `LIMES_TOOLHOST_IMAGE`) and reports its real status at
  `GET /api/toolhost`; without active tools it starts no container.
6. **Mounts, user and environment.** See [What the console container gets](#what-the-console-container-gets).
7. **Wait and print.** It polls `http://127.0.0.1:<port>/api/health` for up to 30 s while checking the container is running. On failure it prints the
  log tail (token redacted), stops any bridge it started, removes the container it started and exits non-zero. On success it prints `URL:
  http://127.0.0.1:<port>/` and `Token: <token>` once.
8. **Block or detach.** By default it opens the browser (unless `--no-open`/`LIMES_NO_BROWSER`; the opener gets only the base URL and a filtered
  environment — no console token, provider key, service token or bridge token) and blocks until the container exits or SIGINT/SIGTERM. On a signal it
  stops/removes the container it started **and stops the bridge it started**; a container exiting on its own is reported as an error (bridge stopped
  too). With `--detach` it returns after printing (no browser); container and bridge keep running and `limes-console down` stops both.

## What the console container gets

The console container runs the image's own entrypoint (`limes-console`, which runs `serve` with no arguments) with this environment (names and values
are the contract, not examples):

| variable | value |
|---|---|
| `LIMES_CONSOLE_TOKEN` | fresh 64-hex token for this `start` |
| `LIMES_CONSOLE_LISTEN` | `0.0.0.0:18991` (the published port is reached through the network) |
| `LIMES_HOME` | `/state` |
| `LIMES_UI_DIST` | `/ui` |
| `LIMES_LAUNCHER` | `socket` |
| `LIMES_LAUNCHER_PROFILE` | `kiri`, `docker` or `podman` (from `config.json`) |
| `LIMES_LAUNCHER_SOCKET` | `/run/runtime.sock` |
| `LIMES_LAUNCHER_HOST_HOME` | the host's realpath of the state home (daemon-visible) |
| `LIMES_LAUNCHER_NETWORK` | `limes-console-net` |
| `LIMES_LAUNCHER_MCP_INTERNAL_URL` | `http://limes-console:18991` |
| `LIMES_MCP_INTERNAL_TOKEN` | fresh service token for the console ↔ gateway lease/MCP channel |
| `LIMES_LAUNCHER_PROVIDER_LEASE` | `1` — the local gateway always leases from the console (no `provider.key`) |
| `LIMES_CONSOLE_SECRETS_DIR` | `/config/secrets` (the console's own secret store; values only) |
| `LIMES_CONSOLE_CONFIG_DIR` | `/config` (for config-dir `git.token` fallback) |
| `LIMES_TOOLHOST_IMAGE` | the managed toolhost image (`LIMES_TOOLHOST_IMAGE` on the host, default `limes-toolhost:dev`) |
| `LIMES_LAUNCHER_IMAGE` | the session image (`config.image`, default `limes:dev`) |
| `LIMES_LAUNCHER_USER` | agent user inside sessions (default `1000:1000` as root, else host uid:gid) |
| `LIMES_LAUNCHER_SELINUX` | `on` or `off`, resolved on the host from `LIMES_LAUNCHER_SELINUX` |
| `LIMES_AUDIT_FILE` | `/state/audit/usage.jsonl` |
| `LIMES_LAUNCHER_API_BASE`, `LIMES_LAUNCHER_API_STYLE` | passed when set on the host |
| `LIMES_PERSON_LABEL` | passed when set on the host; otherwise the console's `person` default applies |
| `LIMES_TOOLHOST_URL` | passed when set on the host (external override; mode `external`) |
| `LIMES_TOOL_AUTO_GLOBAL`, `LIMES_TOOL_PROPOSALS` | passed when set on the host |
| `LIMES_HOST_BRIDGE_URL`, `LIMES_HOST_BRIDGE_TOKEN` | P2: the local host bridge's loopback URL and per-`start` 64-hex token, set **only when the bridge started** (never logged/persisted; `GET /api/host` returns them as `host_bridge`; absent → `host_bridge: null`) |
| `LIMES_MAX_UPLOAD_BYTES`, `LIMES_MAX_SESSION_SOURCE_BYTES`, `LIMES_MAX_SOURCES`, `LIMES_MAX_ARTIFACT_BYTES`, `LIMES_MAX_ARTIFACTS`, `LIMES_UPLOAD_TTL_SECONDS`, `LIMES_MAX_PREVIEW_BYTES`, `LIMES_MAX_TREE_ENTRIES`, `LIMES_MAX_TREE_DEPTH` | forwarded when set on the host (file-I/O limits; see [Files and outputs](#files-and-outputs)) |

Mounts:

| host source | in the container | mode |
|---|---|---|
| state home (`$LIMES_HOME`) | `/state` | rw |
| config dir (`config.json`, `git.token`) | `/config` | ro |
| `<config>/secrets` (console-owned secret store) | `/config/secrets` | rw |
| runtime socket | `/run/runtime.sock` | ro |

The nested read-write `secrets` mount over the read-only `/config` is the only writable part of the config directory; it never enters a session
container, and the console container gets only `/state`, `/config`, `/config/secrets` and the runtime socket.

**User and ownership.** When `start` runs as root (the root bootstrap) the console container runs as `0:0` and gets neither `--group-add` nor
`--userns=keep-id` — including on Podman, which is rootful in this case (rootful Podman rejects keep-id). The existing root ownership rules hand
`sessions/<id>` and `ephemeral/<id>` to `LIMES_LAUNCHER_USER` and the audit directory (plus an existing regular ledger) to image user `1000:1000`;
a failed chown fails the start before any container runs. A non-root bootstrap runs the console as the host `uid:gid` with no chown and assumes
rootless Podman: it adds `--userns=keep-id` on Podman (rootless keep-id maps the invoking host user), the runtime socket's numeric group on Docker,
and on Kiri both the socket's numeric group and group `0` (Kiri's bind-mounted socket appears `root:root` `0660` inside the container, as on
Windows/Kiri). A non-root bootstrap against a rootful Podman daemon is not auto-detected: keep-id is only valid for rootless Podman, so use the root
bootstrap (or explicit user/socket setup) for a rootful daemon.

Session agent and gateway containers follow the same split: on rootless Podman both get `UsernsMode: keep-id` (so the gateway can write the
host-owned `/audit` ledger as well as the agent's state binds); on rootful Podman, Docker and Kiri neither gets `UsernsMode`. The agent always keeps
`User: LIMES_LAUNCHER_USER`; the gateway keeps the image default user (`1000:1000`). SELinux `:z` follows the resolved `on`/`off` rule.
`LIMES_LAUNCHER_USER=0:0` runs session agents as root. The config dir and secret store stay outside the state home, and `/config` +
`/config/secrets` are mounted in the console container only — session containers never receive them.

## `config.json`, the secret store and `git.token`

`config.json` (`0600`, version 1, pretty-printed with a trailing newline) is intentionally small and contains no secret:

```json
{
  "version": 1,
  "runtime": "docker",
  "command": "/usr/bin/docker",
  "image": "limes:dev",
  "console_image": "limes-console:dev",
  "ui_dist": "/ui",
  "listen": "127.0.0.1:18991",
  "socket": "/var/run/docker.sock"
}
```

| field | meaning |
|---|---|
| `version` | Config schema version; currently `1`. |
| `runtime` | `kiri`, `docker` or `podman` — the runtime profile. |
| `command` | Resolved runtime command path used for probes and launches. |
| `image` | Session container image (`--image`). |
| `console_image` | Console container image (`--console-image`, default `limes-console:dev`). |
| `ui_dist` | Absolute UI path recorded by setup; `/ui` when no host UI was found. |
| `listen` | Host listen address; default `127.0.0.1:18991` (its port is published). |
| `socket` | Resolved Docker-compatible runtime socket; absent in an older v1 file (derived at `start` from the runtime or `LIMES_CONSOLE_SOCKET`). |

`config.json` has no token, secret, secret-store path, person label, quota or retention field (those are environment-driven; the audit path is
fixed under `/state`; tokens are generated per start). `console_image` and `socket` were added without bumping `version`; an older v1 file still loads
(`console_image` defaults to `limes-console:dev`, socket derived at `start`). Fields are validated on load: `version` is the number 1, `runtime` one
of kiri/docker/podman, `ui_dist` an absolute path, `listen` a socket address, no required string empty. Config dir is `0700` if created and
`config.json` `0600`. Modes are enforced on POSIX; the Windows branch is implemented but not exercised, so protect the config dir with Windows ACLs
there.

**The config directory holds three things:** `config.json`; the console-owned **`secrets/`** store (`0700`, created by `setup`/`start`, mounted
read-write at `/config/secrets`); and an optional **`git.token`** (`0600`) for Git-over-HTTPS repository sources and skill import. There is **no
`provider.key`**: `setup` never reads or writes one, and `start` never requires one. Providers and MCP credentials are entered in the console, stored
as files in `secrets/` and referenced from `console.db`; the gateway always leases from the console on the local path.

- **Git token resolution (console-side only):** `LIMES_GIT_TOKEN` → `LIMES_GIT_TOKEN_FILE` → config-directory `git.token` (the parent of
  `LIMES_CONSOLE_SECRETS_DIR`, else `LIMES_CONSOLE_CONFIG_DIR`, else a legacy `LIMES_PROVIDER_KEY_FILE` sibling) → anonymous. `LIMES_GIT_USERNAME`
  defaults to `x-access-token`. `start` mounts `/config` read-only and forwards none of the three env vars, so use `<config>/git.token` (`0600`).
- **Secret store resolution (`LIMES_CONSOLE_SECRETS_DIR`):** explicit value; else a legacy `LIMES_PROVIDER_KEY_FILE`'s directory `secrets/` (K8s /
  legacy); else the sibling `<home>.secrets` for `serve`/tests (outside the home the agent mounts read-only). The local container always sets `/config/secrets`. Files are `<dir>/<sec_<24hex>>` (`0600`,
  dir `0700`, written atomically), values byte-for-byte. The DB, audit, catalogs, logs and argv carry only the id; `GET /api/secrets` returns
  metadata and a fingerprint.
- **Git token (P1b and skills):** only `console/launcher/git.mbt`/`skills.mbt` read it, only into the short-lived `git` child env; never argv, logs,
  DB, source rows, launch records, the gateway or the agent; errors redact it.

### Home and config directory are separate on purpose

| what | default | contains |
|---|---|---|
| home | `$LIMES_HOME`, else `~/.limes` (Windows/Kiri default `<WSL home>/.limes` on ext4; macOS console state is the `limes-console-state` volume, `~/.limes` is only bridge state) | `console.db` (+ `-wal`/`-shm`; SQLite WAL, schema v7: launches, idempotency, 25-action console audit, file-facts metadata, projects, tool rows/control events, the registry tables for providers/MCP servers/skills/secrets metadata/toolhost, and the v7 outbox for derived MCP catalogs + tool active dirs), `sessions/` (the session record, incl. the host's durable journal/checkpoint), `files/` (host-owned snapshot blobs; legacy `.imported` markers), `tools/` (candidate/active tool artifacts written by `console/durable/tools.mbt` — candidates authoritative, `active/` a derived outbox-backed projection; plus the managed toolhost's `state/` idempotency facts), `skills/` (Git-imported skill bytes), `ephemeral/`, `human/`, `workspaces/` (including `sources/`), `uploads/` staging, `audit/usage.jsonl`, `mcp/catalog.json` + `mcp/catalogs/<session>.json`; `launches.jsonl` / `console-audit.jsonl` are legacy import inputs only |
| config dir | `--config-dir`, `LIMES_CONSOLE_CONFIG_DIR`, else `$HOME/.config/limes` (Windows `%APPDATA%\limes`) | `config.json`, `secrets/` (secret values, `0700`; `/config/secrets` in the container), optional `git.token` (`0600`) |

The host, `limes-session`, the launcher and the console share the home rule. A deployment that relied on the old relative `./.limes` default moves the
directory or sets `LIMES_HOME`. The console token is either generated by the host entry or supplied as `LIMES_CONSOLE_TOKEN`; it is never stored in
the config directory.

The separation is a security property: the state home is mounted read-write at `/state` in the console container and into session state binds, while
the config dir, secret store and Git token live outside it (mounted into the console container only). If the config dir or secret store lived under
the home, that mount would put secrets within the agent's reach. `setup` and `start` therefore refuse a same-directory or nested layout, and Linux
`start` additionally refuses obviously unsafe state homes — `$HOME` itself, `/`, `/root` and `/tmp` — because `/state` is mounted read-write and
holds sessions and the control-plane store; the normal default `~/.limes` (a dedicated directory under `$HOME`) keeps working. If a shell sets
`LIMES_HOME` to `$HOME` itself, move it to a dedicated directory such as `~/.limes`.

## Sessions: the socket launcher

A session the console starts on a single host is the same sibling pair `deploy/container/run.sh` creates, made through the Engine API instead of the
CLI:

- the **agent container** first (`limes` as PID 1, no provider key, the read-only workspace seed, its state directory, the read-only human channel and
  `<home>/skills` read-only at `/skills` with `LIMES_SKILLS=/skills`);
- the **gateway container** with `NetworkMode: container:<agent>` (shares only the agent's network namespace; gets no key at launch — it leases the
  provider and MCP credentials from the console: `LIMES_PROVIDER_LEASE=1` + internal URL/token; gets the usage-ledger directory at `/audit` only);
- both on `limes-console-net` with the session labels, and both removed by `DELETE /api/sessions/{id}` after the launcher verifies the labels and the
  container IDs it captured;
- the console-managed **`limes-toolhost`** container is on the same network (active tool dir read-only at `/tools`), started idempotently by the
  console; a missing image or stopped container leaves active DB tools unserved and is reported in the Toolhost view.

`LIMES_LAUNCHER_HOST_HOME` is the daemon-visible state root. The launcher derives the state, workspace, human and audit bind sources from it and
accepts only workspaces under the state root (`<home>/workspaces/<session>`); a request naming a workspace outside it is refused. The workspace is the
read-only seed; the session's writable copy is `<home>/ephemeral/<session>/work`, and the human side is `<home>/human/<session>/inbox.jsonl`, mounted
read-only at `/human`.

The gateway reaches the console at `http://limes-console:18991` and the managed toolhost at `http://limes-toolhost:19876/mcp`; the console's
internal lease/MCP API is not published on the host. Provider leasing is enabled when both `LIMES_LAUNCHER_MCP_INTERNAL_URL` and
`LIMES_MCP_INTERNAL_TOKEN` are set, which the host bootstrap always does (`LIMES_LAUNCHER_PROVIDER_LEASE=1`); the local path passes no provider key
at all. The legacy `LIMES_PROVIDER_KEY_FILE` path remains only for K8s/legacy deployments (`serve` or the legacy host-CLI launcher) and only reaches
the gateway.

### Soft stop

`POST /api/sessions/{id}/stop` for a running socket session resolves the recorded agent container and sends `POST
/containers/<agent>/kill?signal=SIGUSR1` through the Engine API. `limes` is PID 1 in the agent container (the image entrypoint `exec`s it and socket
launches pass no `LIMES_DONE_FILE`), so the existing human-stop listener fires: the in-flight command's process group is killed and the run returns
exit 130 as a normal tool result. The capability `stop_command` is true for a running socket session. On error the API returns 409 with a clear
message; the destructive `DELETE /api/sessions/{id}` remains the stop that removes the containers. Kubernetes stays 501 (a Pod is its own PID
namespace), and the legacy host-CLI `local` launcher keeps `host.pid` + `SIGUSR1`.

### Usage ledger and directory ownership

The socket launcher uses the same local rules the host-native console did:

- **Usage ledger.** On the containerized local path `start` sets `LIMES_AUDIT_FILE=/state/audit/usage.jsonl` in the console container (a host
  `LIMES_AUDIT_FILE` is ignored), so the console resolves `<home>/audit/usage.jsonl`, creates its host directory and the socket launcher mounts that
  directory read-write at `/audit` in the **gateway container only**, with `LIMES_AUDIT_FILE=/audit/usage.jsonl` on the gateway. When the console is run
  by hand with `serve` or the legacy host-CLI launcher, the launcher still resolves `LIMES_AUDIT_FILE` (or `<home>/audit/usage.jsonl`), keeps its
  basename under `/audit`, and applies the same directory rules: inside `LIMES_HOME` only `<home>/audit` and its subdirectories are allowed; the home,
  its ancestors and every other in-home location are refused, and a directory outside the home is allowed. K8s keeps its own `/audit` volume.
- **Ownership.** A root bootstrap (rootful Podman, Docker or Kiri) runs the console container as `0:0` with no keep-id and the existing root rules chown
  `sessions/<id>` and `ephemeral/<id>` to `LIMES_LAUNCHER_USER` and the audit directory (plus an existing regular ledger) to `1000:1000`; a failed chown
  fails the start before any container runs. A non-root bootstrap runs the console as the host uid:gid and does no chown; on rootless Podman the agent and
  gateway both get `UsernsMode: keep-id` so they map to the host user (the gateway needs it to write the host-owned `/audit` ledger), while Docker/Kiri
  sessions omit keep-id and the agent runs as `LIMES_LAUNCHER_USER`. Local `keep-id` and non-1000 host-user combinations are unit-tested, not
  live-verified (see [limits](limitations.md#console-deployment-and-session-files)).

## Files and outputs

A person chooses a session's input (uploaded files, a local folder snapshot, a Git repository or a **Project**), adds **human files** to a running
session, takes deliverables out, saves chosen files to a local folder, exports a patch and pushes a branch — P0, P0.1, **P1a**, **P1b** and **P2** of
[ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md); the local folder bridge shipped in v0.20.0 ([ADR
0034](adr/0034-local-host-bridge.md)). The model is **Sources → Workspace → Artifacts**, with human files on the human channel:

- **Sources** — uploads materialized under `<home>/workspaces/<session>/sources/<relpath>`, one Git repository cloned at
  `<home>/workspaces/<session>/` (`.git` included), or a **Project** (repo + person instructions); seed read-only to the agent; metadata in
  `console.db` (`file_sessions`, `sources`, `projects`; schema v7; legacy `files/<session>/sources.json` imported once).
- **Human files** — attached to a **running** session on the human channel (`<home>/human/<session>/files/<relpath>`, read-only at
  `/human/files/<relpath>`); not sources, no seed copy, no restart, no auto message; metadata in `console.db` (`human_files`, since schema v2; current v7). See [Human
  files](#human-files-in-a-running-session-humanfiles).
- **Workspace** — ephemeral copy `<home>/ephemeral/<session>/work` which the agent edits; `workspace.diff` sits next to it.
- **Artifacts** — files under `outputs/` snapshotted once the session is not running, pinned workspace files (**Keep as output**), and model-declared
  `outputs/artifacts.json` entries (`from: "declared"`); metadata in `console.db` (`artifacts`), bytes under `<home>/files/<session>/artifacts/` (legacy
  `artifacts.json` imported once).

### Attach files to a new session

In the New-session form, **Attach files** selects one or more files (multi-select; drag-and-drop over the form works when the browser supports it).
With the **host bridge** running, **Open a folder…** stages the chosen folder's files under their relative names through the same upload API
([P2](#the-local-host-bridge-p2-open-a-folder--save-to-folder)). Each file is staged before submit: `POST /api/uploads` with `{name, size, sha256?}`,
then `PUT /api/uploads/{id}/content` with the raw bytes. Upload starts when Create is pressed; the form shows "Uploading… n/N", reuses
already-uploaded staged ids on retry, and lets you remove a file before submit. **Run commands** is off by default and attaching files **never** ticks
or locks it (disabled only while a create/upload is in flight). With files attached and the box unticked, Create is disabled and Ctrl/⌘+Enter posts
nothing; the hint reads "Files are read through shell commands; tick Run commands to continue, or remove the files. The agent works in a throwaway
copy." and the blocked submit shows the same sentence. Ticking grants shell for the files; removing one of several keeps the tick, and removing the
last file resets it to off (P0.1 explicit consent). A repository or project uses the same gate: unticked, Create is disabled and Ctrl/⌘+Enter shows
the hint — for a repository, "A repository is read through shell commands; tick Run commands to continue, or clear the repository. The agent works in
a throwaway copy."; for a project, "A project clones its repository and reads it through shell commands; tick Run commands to continue, or clear the
project. The agent works in a throwaway copy." Ticked, the hint confirms Run commands is on and that the agent works in a throwaway copy; clearing the
last source resets the tick to off.

The create body is `{"task": …, "model": …?, "allow_shell": true, "sources": [{"kind":"upload","upload_id":"…"}]}` (`sources` only when files are
attached). API clients must pass `allow_shell: true` when attaching sources; a tool-first session with sources is refused with 400 (see [Shell
requirement](#shell-requirement)).

### Repository sources (Git, P1b)

The New-session form also accepts a **Repository** (`Repository URL` + optional `Ref`) or a **Project** select. Hints say one source per session
("attached files, a repository, or a project"), that the console clones before launch (`https://`, `http://` or `file://`; no SSH; credentials come
from the console's git token, never typed there), and that a project clones its repository and writes its instructions to `/human/project.md` (empty
list: "No projects yet — create one under Projects."; select starts at `No project (plain session)`). One source mode per session: typing a repository
clears staged files and the selected project, selecting a project clears the repository fields and staged files, and attaching files clears the
repository/project; the API refuses a mix (`sources` cannot mix Git with uploads; `project_id` is mutually exclusive with `sources`) with 400. A
repository/project session is still a **shell session**: `allow_shell: true`, the explicit **Run commands** tick (choosing a repo/project never ticks
it), `files: true`, and on K8s the shared session-storage claim; a tool-first session with a repository/project is refused with the same 400 naming
the grant.

- **Seed layout.** Cloned into `<home>/workspaces/<session>/` (the seed root, not `sources/`); `.git` is copied to the ephemeral work copy and
  **excluded from `workspace.diff`**; no live shared checkout, every session gets its own seed, read-only at `/work`; only the host/launcher writes it.
- **Clone bounds.** `git clone` runs in the console launcher with a 120 s timeout. `HEAD` is resolved to a 40-lowercase-hex commit and recorded in
  `sources.commit`; the whole seed (including `.git`) must fit `LIMES_MAX_SESSION_SOURCE_BYTES` (128 MiB default), else the seed is removed and the
  create fails with **413** (`too large: …`). A 7–40 hex commit ref does a full clone + detached checkout; any other ref is a shallow `--depth 1` clone
  (`--branch <ref>` when given). Invalid URL/ref and clone/auth/remote failures are **400**; a non-empty seed or existing file-facts mode is **409**;
  missing `git`, a configured token-file error, or a DB/human-channel failure is **500**. Any failure leaves no containers running; a launch failure
  rolls the seed and DB rows back best-effort and keeps the file-facts state clean.
- **URLs and refs.** URL: trimmed `https://`, `http://` (local/dev) or `file://` (local/offline and tests only); no `ssh://`, `git@host:path`, other
  schemes, credentials in the URL (`user@host`), control/whitespace or a leading `-`. `http(s)` needs a non-empty host; `file://` needs an absolute
  path. An optional ref is ≤200 bytes: branch/tag (shallow; `refs/heads/...` allowed) or 7–40 hex commit (full clone); no traversal (`..`, `//`),
  leading `-`, whitespace/control, or `.lock` suffix. Invalid inputs are 400 and never echo credentials. **SSH remotes are not supported** (no keys in
  the image); use an HTTPS URL with a token or a `file://` path for local tests.
- **Token and username (console-side only).** Resolution is `LIMES_GIT_TOKEN` → `LIMES_GIT_TOKEN_FILE` → config-directory `git.token` (parent of
  `LIMES_CONSOLE_SECRETS_DIR`, else `LIMES_CONSOLE_CONFIG_DIR`, else a legacy `LIMES_PROVIDER_KEY_FILE` sibling; `/config/git.token` locally; absent
  → anonymous; unreadable → error) → anonymous; `LIMES_GIT_USERNAME` defaults to `x-access-token` (`oauth2` for GitLab). The bootstrap mounts
  `/config` read-only and does **not** forward the three git env vars, so use the config-dir `git.token` (`0600`); env/file forms and custom
  usernames are for `serve`, Kubernetes or a hand-run container. The token is read only by
  the launcher and enters only the `git` child env — never argv, logs, `console.db`, source rows, launch records, the gateway or the agent; errors
  redact it; `LIMES_GIT_TOKEN[_FILE]` are filtered from session env. **Never put credentials in the repository URL.** Full mechanics:
  [architecture](architecture.md#session-files-sources-workspace-artifacts).

- **Sources view/API.** `GET /api/sessions/{id}/sources` returns the Git entry `{id, kind:"git", title, path:"", bytes:0, sha256:"",
  original_name:url, url, ref?, commit, created_at}`; the Sources tab renders title, URL, ref (if any) and resolved commit with no download button. `GET
  …/sources/{sid}/content` for a Git source is 400 (`source "<sid>" is a git repository, not a downloadable file`); the repository is read in the
  workspace, not downloaded as a source file.

### Projects

A **Project** is a saved `{name, repo_url, ref?, instructions}` template: the repo to clone plus person-authored instructions. Projects are
persistent console records (`console.db` `projects`, schema v7) managed via `/api/projects` (`GET/POST /api/projects`, `GET/PUT/DELETE
/api/projects/{id}`; bearer auth; exact routes; `Allow` `GET,POST` on the collection and `GET,PUT,DELETE` on an item). The **Projects** view lists,
creates, deletes and uses projects; the UI has **no edit form** — full-replace `PUT` and item `GET` are API-only.

- **Fields and limits.** `name` trimmed, 1–100 bytes, no control; `repo_url` follows the Git URL rules; `ref` optional and follows the ref rules;
  `instructions` optional (default empty), ≤16,384 bytes; `id` is `prj_<24 hex>`; `created_at`/`updated_at` Unix seconds. `PUT` is a full replace;
  `DELETE` returns 204. Audit actions: `project_create`, `project_update`, `project_delete`.
- **Using a project for a new session.** Pick it in the New form (or `POST /api/sessions` with `{"project_id": "prj_…"}` and no `sources`). The
  session clones the project's `repo_url`/`ref` into its own seed; `project_id` is recorded in the launch record and session API JSON (list/detail), and
  the detail header shows a project tag button; the sidebar does not show it (it is not a DB foreign key). An unknown id on session create is 400
  (`project "<id>" does not exist`); `GET/PUT/DELETE /api/projects/{id}` answer 404 for an unknown or malformed id. There is **no live shared
  checkout**: every session gets its own seed and ephemeral copy.
- **Instructions at `/human/project.md`.** Non-empty instructions are written verbatim to `<home>/human/<session>/project.md` (`0644` in `0755` dirs,
  like human files; on K8s the Pod sees it only when the human claim is shared), read-only at `/human/project.md`. They are **person-authored
  environment input**, not injected into the model's prompt; the model decides whether to read the file.
- **Deleting a project** removes only the project row; existing sessions keep their repo source, seed, launch-record `project_id` and `project.md`,
  and remote branches are untouched. Updating or deleting a project never rewrites a running or finished session.

### Export a patch and push a branch

`workspace.diff` is the review unit; a repo session's seed/remote are only touched by the person's push action. It is a standard unified diff:
one `diff --git a/<path> b/<path>` header and one `---`/`+++` pair per file, followed by every hunk; modified and added files use `a/`/`b/` paths
(added files carry `new file mode 100644|100755` and `--- /dev/null`), **deleted files carry `deleted file mode 100644|100755` and full removal
hunks with `+++ /dev/null`**, and a binary/non-UTF-8 file is `Binary files differ`. The text patch passes `git apply --check` for the covered
modified/added/deleted cases (paths with spaces are not quoted, so those still need care). Deletions appear both as a `changes` entry (`removed`) and
in the patch text, so patch export and Save-to-folder see them.

- **Download patch.** `GET /api/sessions/{id}/export/patch` (and `HEAD`) returns the host-written `workspace.diff` as an attachment (`text/plain;
  charset=utf-8`, `Content-Disposition: attachment; filename="limes-<id>.patch"`, `nosniff`). **404 only before the host has written `workspace.diff`**
  (`no diff has been written for session "<id>" yet`); a **finished session with no changes has an empty `workspace.diff`**, so both `GET …/diff` and
  `GET/HEAD …/export/patch` return **200 with an empty body** (empty attachment), not 404. 413 over the 16 MiB diff read bound; `HEAD` is metadata only;
  both unaudited. The UI's **Download patch** fetches it with the bearer token and downloads `limes-<id>.patch` (pre-write 404 → "no patch to export
  yet: no diff has been written for this session"; finished no-change → empty patch). It is available whenever the Files view is open (server allows any
  session; only push is gated) and is the same diff as the Diff tab (not `git format-patch`); artifacts download individually — a zip bundle is future.
- **Push branch.** `POST /api/sessions/{id}/push` with `{"branch":"…"}` (optional) is a **person action** on a finished repo session. The launcher
  stages all changes in `ephemeral/<session>/work` (`git add -A`); if anything is staged it commits with author `Limes <agent@localhost>` and message
  `limes: session <id>`; then it pushes `HEAD:refs/heads/<branch>` to the repo source's remote URL **without force**, using the same token/env/timeout
  rules as clone (120 s). The seed, `workspace.diff` and the source row are not changed; a commit in the disposable work copy is allowed. The default
  branch is `limes/<session>`; a branch is 1–200 bytes of `[A-Za-z0-9._/-]` with no leading `-`/`/`, no `..`/`//`, no `.lock`, no `refs/` prefix (400
  otherwise). Response: `200 {session, branch, commit, pushed:true}`; `git_push` is the audit action (never the token or URL credentials).
- **Push errors.** 409 for: no Git source (`session "<id>" has no git repository source`), still running (`session "<id>" is still running: stop it
  before pushing`), missing work copy (`the working copy for session "<id>" is gone; nothing to push`), no changes (`no changes to push: session "<id>"
  has no commits or working-tree changes beyond <base>`; **no remote branch is created**), and remote/auth/push failure (`push failed for branch
  "<branch>": <redacted detail>`). Invalid body/branch is 400; missing `git`, a configured token-file error or an internal failure is 500. A failed
  attempt after auth/scope is audited as `git_push` false. The UI's **Push branch** control (optional branch input, placeholder `limes/<session>`; blank
  sends `{}`) is disabled while the session runs, while sources load, or for a non-repo session, with a title explaining why; success shows `pushed
  <branch> at <commit>` and clears the input, failure keeps the typed branch and shows `could not push the branch (HTTP N): <error>`. There is **no
  force push, no PR creation/`gh`, no GitHub App auth and no push from the model**.

### The local host bridge (P2): Open a folder / Save to folder

**P2** of [ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md) shipped in v0.20.0 ([ADR 0034](adr/0034-local-host-bridge.md)). On a
**local host entry** the console gains two actions that copy a person's folder in and write chosen files back out — without host mounts and without
live sync:

- **Open a folder…** (New session) — pick a local folder in a host-owned native picker, review the summary (including skipped entries), confirm, and
  the files are staged and attached to the new session as ordinary **sources** under their relative names. Nothing runs until the person ticks **Run
  commands** and Creates.
- **Save to folder…** (Files view) — pick artifacts and/or changed workspace files (parsed from the session's `/diff`, accepting both `diff --git` and
  headerless `---`/`+++` unified diffs, including deletion-only and added files), choose a destination folder in the native picker, review overwrite
  / changed-since-snapshot warnings, confirm, and the chosen files are written there with workspace-relative paths preserved.

Contract: [ADR 0034](adr/0034-local-host-bridge.md). Lifecycle, state file, picker, env, limits, write safety and troubleshooting: [Operations: Local
host bridge](operations.md#local-host-bridge); non-goals: [Limitations](limitations.md#local-host-bridge-p2); coverage:
[Verification](verification.md#the-local-host-bridge-p2).

**Where the bridge runs.** `start`/`up` starts the loopback bridge and passes its URL/token into the console only when up; the **browser calls it
directly** and the console never learns a folder path. `GET /api/host` reports `host_bridge: null` when none runs (K8s, remote, `serve` without env,
failed start) or `{"url","token"}` when one does; the token is never in `/api/health`, logs, URLs, DB, audit, session env or the prompt. Only the
host-owned picker creates a grant (the browser cannot name a path). Lifecycle, state file, picker, limits and troubleshooting: [Operations: Local host
bridge](operations.md#local-host-bridge).

**Open a folder… (New session).** `#open-folder` (marker classes `attach-button open-folder`; shown only when `files` is true and a valid
`host_bridge` is present) opens the picker; the `#folder-snapshot` panel appears only on a grant or picker error. With `files: false` the existing
file controls are off (`#new-files-unavailable`); with files on but no/invalid bridge the button is hidden and `#open-folder-unavailable` states the
fact. The panel has `#folder-name`, `#folder-summary` ("N files, X MB; skipped M entries"), `#folder-skipped` (path — reason, bounded) and **Snapshot
N files** (`#folder-snapshot-confirm`, pluralized: "Snapshot 1 file" / "Snapshot 3 files") / Cancel. An empty folder shows `#folder-empty` ("The
folder is empty") and disables confirm; `#folder-error` carries a bridge/picker error. Nothing is uploaded before confirm. On confirm the page reads
the manifest and each file from the bridge, stages each through the existing `POST /api/uploads` → `PUT /api/uploads/{id}/content` under its relative
name (sending the bridge SHA-256), shows `#folder-progress`, and adds the uploads to the existing staged list. Any failure removes the uploads already
created, keeps the error, and leaves existing staged files alone. From there the existing rules apply: `allow_shell` is still the explicit **Run
commands** tick, Create stays blocked until ticked, and limits and rollback are the console's.

**What a snapshot includes and skips.** The walk is recursive and deterministic (sorted POSIX relative paths). It **skips and lists** (never follows):
VCS/build directories (`.git`, `.hg`, `.svn`, `.jj`, `node_modules`, `target`, `_build`, `.mooncakes`, `__pycache__`, `.venv`, `venv`, `dist`; one
entry per skipped directory); symlinks (`symlink`), non-regular files (`not a regular file`) and unreadable entries (`unreadable`); and **secret
patterns, always and with no override in P2** (basename, case-insensitive): files starting `.env`, names starting
`id_rsa`/`id_ed25519`/`id_ecdsa`/`id_dsa`, suffixes `.pem`/`.key`/`.p12`/`.pfx`, names `credentials`/`credentials.*`, `.netrc`, `.npmrc`,
`.git-credentials`, `.pgpass`, `.htpasswd`, `secrets.*`; directories `.ssh`, `.aws`, `.gnupg`, `.kube` (`secret pattern (never snapshotted)`). The
summary lists the first 200 skipped entries in byte-sorted order; when more exist, `truncated: true` and the last entry is `{path:"…", kind:"file",
reason:"truncated"}`. Limits are `LIMES_HOST_BRIDGE_MAX_FILES` 200, `LIMES_HOST_BRIDGE_MAX_BYTES` 128 MiB, `LIMES_HOST_BRIDGE_MAX_FILE_BYTES` 32 MiB
(`413` before any bytes move); the console's own `FileLimits` still apply to the uploads. The grant records each file's size and SHA-256: a read names
exactly one manifest path, never follows symlinks and re-hashes, returning `409 {"error":"file changed since snapshot: <path>; re-pick the folder"}`
on a change (or a removed/symlinked file). Changed-since-snapshot compares a destination only with the baseline of a snapshot grant **whose root is
that same destination folder** picked in the same bridge session (most recent matching snapshot); an existing file never snapshotted is still an
overwrite. Grants are in memory (max 64, oldest evicted; restart drops them); nothing is persisted.

**Save to folder… (Files view).** `#files-save-folder` (marker classes `cancel files-save-folder`) opens `#save-folder-panel`; with files on but
no/invalid bridge the button is hidden and `#save-folder-unavailable` states the fact (with `files: false` Files controls are off). Candidates come
from `GET /api/sessions/{id}/artifacts` (checked by default; per-row id `#save-file-<i>`, `.save-check`/`.save-candidate-label` classes) and changed
workspace files from `GET /api/sessions/{id}/diff` (default unchecked); artifacts win when a path is in both. **Choose folder…** (`#save-pick-folder`)
opens the picker (save purpose) and shows `#save-destination` (`Destination: <name>`, never a path); **Save N files** (`#save-confirm`, "Save 1
file"/"Save 3 files") is enabled with a destination and at least one selected file. Bytes come from the existing download endpoints (artifacts via
`GET /api/sessions/{id}/artifacts/{aid}` — audited `artifact_download`; changed files via `GET /api/sessions/{id}/workspace/file?path=…&download=1`; a
missing changed file (404) is skipped, appending `; skipped N file(s) no longer in the workspace`), then the page calls the bridge `plan` (writes
nothing; reports `overwrites` and changed-since-snapshot files; on Linux a changed-since target is in **both**). If either list is non-empty,
`#save-warning` requires **Overwrite and save** (`#save-confirm-overwrite`). A write is one raw `POST /grants/{id}/files?path=…&confirm=0|1` per file,
atomic (temp file, fsync, rename), creating missing parent dirs; a `409` re-plans and re-warns; failures keep the panel and report which files
wrote/failed. Success closes the panel with `Saved N file(s) to <destination name>`; if every selected changed file vanished and nothing was written,
it reads `No files were written. Skipped (no longer in the workspace): <path>` (no `#save-error`). Paths are preserved relative to the destination
(e.g. `outputs/report.md`); export does **not** apply snapshot skip rules. Re-verification, changed-since-snapshot and write limits (200 paths/plan,
32 MiB/file, symlink/path refusals): [Operations: Local host bridge](operations.md#local-host-bridge) and
[Limitations](limitations.md#local-host-bridge-p2).

### Attach flow

1. **Stage.** `POST /api/uploads` validates the relative name and size before any bytes move and creates `<home>/uploads/<upload-id>/` (`meta.json`,
  `blob`, both `0600` in a `0700` directory). `PUT …/content` appends the raw `application/octet-stream` bytes and checks the declared size and optional
  sha256; `upload_finish` marks staging complete. A staged upload is not a source yet; it expires after the TTL (one hour), is removed by the TTL sweep
  (opportunistic when a new upload begins) or by `DELETE /api/uploads/{id}`.
2. **Create, run, after.** `POST /api/sessions` validates the ids, normalizes names to `sources/<relpath>`, enforces limits and refuses duplicate
  target names (409; the UI keeps the form and shows the sentence, so the person renames and retries), then resolves the session and materializes the seed plus `file_sessions`/`sources` rows **before**
  `launcher.start` creates any container or Pod — an existing materialized target (or a session already in `file_sessions`) is refused, never
  overwritten. The launcher seeds `<home>/ephemeral/<session>/work`; the agent runs with `/work` read-only (so `/work/sources/…`) and edits only the
  ephemeral copy, seeing no difference between a source and an ordinary seed file. On launch success consumed staging is deleted and an `attach` audit
  row is recorded; on launch failure the seed and file-fact rows roll back best-effort and staging stays for retry until TTL. A repeated `request_id`
  replays the original session without materializing again. Materialization, rollback and write ownership:
  [architecture](architecture.md#session-files-sources-workspace-artifacts).

Sources are **fixed at creation**: no mid-session add or remove, and their contents are not injected into the prompt — the person's task or the
model's own commands decide what to read. The console records what was attached, when and from where; it records no claim that the model used it.

### Human files in a running session (`/human/files`)

P1a adds **human files** (2026-12-21): in the message composer of a running session, **Attach file** uploads through the same two-step staging flow
and attaches to the session's human channel with `POST /api/sessions/{id}/human-files`. Attaching is not an edit to the sources: no seed copy, no
`sources`/`file_sessions` row, no restart and no change to the source list; the person remains the source authority and the model decides whether to
read them (storage and permission detail: [architecture](architecture.md#session-files-sources-workspace-artifacts)). This slice is **attach + list
only**: there is no human-file content/preview/download route or UI control; the person reads attached files through the workspace/agent (or the
`/human/files/…` path inside the session).

- **Running session only.** The attach control and API require a running session (a launch record with no `stopped_at` and non-terminal `meta.json`);
  otherwise the launcher refuses with `409` and a message starting `human files need a running session: …`.
- **Agent path and permissions.** Bytes live at `<home>/human/<session>/files/<relpath>` on the human channel, mounted read-only at `/human`; dirs
  `0755`, files `0644` (pre-existing human dirs keep their mode) so a different-uid agent can read them; not private/secret, untrusted person input; the
  launcher is the only writer, no overwrite/delete, workspace untouched.

- **No auto message.** Attaching does not write `inbox.jsonl`, send a message or touch the draft. The composer shows a staged row per file while
  uploading and attaching (Retry/Remove); a failure keeps the row and shows an error notice (Retry reuses the staged upload when the attach failed and
  re-uploads when the upload failed); success clears the row and reloads the list, and the notice names the path. The composer lists attached files with
  their agent path and the hint "The agent can read these at /human/files/… (shell sessions)." (hidden when there are none or the endpoint is
  unavailable); the person tells the model where to look.
- **Limits.** Human files **share the source limits** and add no variable: one file ≤ `LIMES_MAX_UPLOAD_BYTES` (32 MiB), per-session count ≤
  `LIMES_MAX_SOURCES` (200), per-session total ≤ `LIMES_MAX_SESSION_SOURCE_BYTES` (128 MiB). Duplicate name, count and total limits are `409`; a file
  over the per-file or session total limit is `413`; an unknown, expired, pending or bad upload reuses the source-upload validation statuses (`400`).
- **No delete; persists.** P1a has no delete, rename or overwrite endpoint. `down` and `DELETE /api/sessions/{id}` keep them; retention prunes only
  `ephemeral/`, and they persist with the human channel. The DB row and the file bytes are separate: deleting or restoring one without the other leaves
  a dangling record.
- **Shell sessions in practice.** `/human/files/…` is a filesystem path; the five imports have no file read, so only a shell session can read it
  (`work.execute`). A tool-first session can be attached a human file through the API while it runs but has no way to read it; the UI hint says "(shell
  sessions)".
- **Kubernetes.** Bytes live on the human claim `limes-human-channels`, not the console state PVC: the console mounts it at `/state/human` and each
  session Pod mounts its `<session>` subPath read-only at `/human`. Attaching needs `LIMES_LAUNCHER_HUMAN_PVC` and the same reachable-human-channel
  check as `POST /messages` (`501` when the launch record's `human_claim` is missing/mismatched; local/socket have no such check). The `human_files`
  rows are in `console.db` on the console's own PVC.
- **Record and audit.** `console.db` (current schema v7) records `human_files` rows since v2 (`id` `hf_<24 hex>`, `session`, `name`, `bytes`, `sha256`, `created_at`,
  unique per session+name); the seventh console audit action is `human_file`, recording success and failed attempts with the session id, never file
  bytes or tokens.

### `outputs/`, declared artifacts, and Keep as output (pin)

Ask the agent to write deliverables under `outputs/` in the workspace (e.g. `outputs/report.md`). A session counts as no longer running when its
launch record has `stopped_at` or `sessions/<session>/meta.json` status is terminal (`done`, `failed`, `cancelled`, `interrupted`). When it is no
longer running, reading the artifacts list snapshots every regular file under `outputs/` (except the manifest `outputs/artifacts.json`) into
host-owned `<home>/files/<session>/artifacts/<artifact-id>/<relpath>`, with an immutable `artifacts` row in `console.db` (`from: "outputs"`,
workspace-relative `path`). A re-written file gets a new id and replaces the earlier entry for the same path; an output removed from `outputs/` keeps
its snapshot as history. A running session's `outputs/` is not snapshotted — the list returns the current artifacts until the session stops.

#### Model-declared artifacts: `outputs/artifacts.json`

The optional **`record_artifact`** path is a **model-written manifest** in the workspace copy, not an MCP tool or new binary (the toolhost has no
workspace mount; a call form remains future). The model writes `outputs/artifacts.json` with shell; the manifest is optional — `outputs/` convention
and pinning work without it. Format:

```json
{
  "version": 1,
  "artifacts": [
    {"path": "outputs/report.md", "title": "Final report"},
    {"path": "analysis/data.csv"}
  ]
}
```

- **Parsing.** Top level must be an object; `version`, when present, must be integer `1` (else ignored); `artifacts` must be an array (else ignored).
  Each entry is an object with string `path` and optional string `title`; the title is trimmed, an empty/default title falls back to the basename, and a
  title longer than 200 UTF-8 bytes skips that entry. Invalid entries are skipped tolerantly — a bad manifest never fails a snapshot. A missing,
  non-regular, symlinked or outside-workdir path is skipped; duplicate declared paths keep the first; `outputs/artifacts.json` itself is never an
  artifact and is excluded from `outputs/` collection.
- **Bounds.** Manifest capped at 256 KiB (larger → declarations ignored, no error) and at `LIMES_MAX_ARTIFACTS` entries (the final artifact count
  limit still applies). A declared file over `LIMES_MAX_ARTIFACT_BYTES` fails the snapshot with `too_large: artifact "<path>" is N bytes; the artifact
  limit is M bytes`; paths are workspace-relative, normalized, no traversal or symlink, and may be under `outputs/` or anywhere else in the copy.
- **Snapshot semantics (`from: "declared"`).** A declared path under `outputs/` **replaces** the convention entry for that path (declared title wins;
  no duplicate); a declared path elsewhere is an additional artifact. Same sha reuses the id and updates `from`/`title` if changed; a changed sha gets a
  new id and removes the old snapshot. Artifacts for paths no longer in `outputs/` or declared are kept as history; pinned artifacts are always kept.
  Bytes live at `files/<session>/artifacts/<artifact-id>/<workspace-relative path>`; rows are saved transactionally; new entries get `created_at` = now,
  reused/history entries keep theirs; the list is ordered by `created_at, id`.
- **UI.** The Outputs tab shows the declared title and the label **declared by the agent** for `from: "declared"`; it notes that the agent may declare
  artifacts in the optional manifest `outputs/artifacts.json` (also when the list is empty), and the empty state names `outputs/`.

Any workspace file can also be **pinned**: **Keep as output** in the Workspace view, or `POST /api/sessions/{id}/artifacts` with `{"path": "…",
"title": "…"?}`. Pinning snapshots the file as `from: "pinned"` (title defaults to the basename). Pinning the same path and bytes again returns the
existing artifact (`201` created, `200` already present); a changed file replaces the entry for that path. Snapshots outlive the working copy and
`ephemeral/` pruning; **listing or pinning before `DELETE`/retention** is how a deliverable is kept.

### Session views: Sources, Workspace, Outputs, Diff

The session detail's **message composer** is separate from the Files pane: it has **Attach file** for [human
files](#human-files-in-a-running-session-humanfiles) and lists attached files with their `/human/files/…` path and the "(shell sessions)" hint;
attaching sends no message. A project-backed session shows a **project tag** button under the detail header (`project: <name>` when loaded, else
`project: <id>`; clicking opens Projects; the sidebar does not show it). The **Files** control opens a pane with four tabs plus a Git-actions row:

- **Sources** — `GET /api/sessions/{id}/sources`: uploads show title, size and path; Download fetches `…/sources/{sid}/content` with the bearer
  header. A Git repository shows title, URL, ref (if requested) and resolved commit with **no download button**.
- **Workspace** — `GET /api/sessions/{id}/workspace`: bounded tree of the working copy (or seed before it exists), running/seed and diff indicators,
  entry count, truncation notice and skipped heavy directories. Clicking a file fetches `…/workspace/file?path=…` and previews text or a raster image;
  unsupported types (`415`) and over-limit files (`413`) show a download-only message. Every file has Download (`…&download=1`) and **Keep as output**.
- **Outputs** — `GET /api/sessions/{id}/artifacts`: cards with title, size, `from` (`from outputs/`, `kept from workspace`, or **declared by the
  agent**) and creation time (`YYYY-MM-DD HH:MM UTC`); Preview (`…/artifacts/{aid}/preview`) and Download (`…/artifacts/{aid}`). The tab notes outputs
  are collected after the session stops and that the agent may declare artifacts in `outputs/artifacts.json`; the empty state names `outputs/`.
- **Diff** — `GET /api/sessions/{id}/diff`: `workspace.diff` as text; `404` before the host has written one ("No diff has been written yet."); a
  finished session with no changes has an empty `workspace.diff`, so `/diff` returns `200` with an empty body.

The New form adds **Repository** (`Repository URL`, optional `Ref`) and **Project** controls (mutually exclusive with file attach and each other; same
explicit **Run commands** tick). The **Projects** view (sidebar **Projects**; shares the right pane with Files/Tools) lists projects and creates them
via its form (success clears and reloads), deletes immediately (no confirmation), and offers **Use for new session** (Run commands stays off); no edit
form. With `files: false` it still lists/creates/deletes records but **Use for new session** is disabled.

Downloads use `fetch` with `Authorization: Bearer` and a blob URL — the token is never in a URL. Previews are safe by construction (UTF-8 text as
`text/plain; charset=utf-8`, raster images with magic-byte checks, **HTML/SVG as source text**, PDFs/others download-only; see
[architecture](architecture.md#preview-and-download-security)); responses carry `nosniff` and downloads `Content-Disposition: attachment`. When `GET
/api/host` reports `files: false`, the New form's file/repo/project controls and **Files** are hidden/disabled with a one-line explanation,
file/human-file endpoints are not called, and a repo/project create is refused 400 (the read-only `none` launcher keeps its 501). The composer's
**Attach file** is enabled only while the session can receive human input (`send_message`), is running, and `files: true`.

### Shell requirement

The five imports have no file API: the agent reads and writes the workspace only through `work.execute` (`bash -lc`). A file, repository or project
session is therefore a shell session; `git` is a console control-plane dependency, not an agent tool, and the agent sees the cloned repository only as
files under `/work`. `work.execute` and batch commands take no per-command `workdir`/`env` — sending either is rejected (`bad-workdir`/`bad-env`), not
silently ignored; each `exec` is a fresh `bash -lc` in the task workdir (`$PWD`, and `$LIMES_WORKDIR` on the local runtime), so
`cd`/exports do not persist — a command changes directory or environment with `cd` or inline assignments (the prompt states this
factually, not as workflow advice; the Freehand boundary is [architecture — Agent shell contract](architecture.md#agent-shell-contract)).
A local shell or agent task's `workdir` must stay inside the
task workdir (relative, or absolute within it; created if missing; `..`, root/prefix and symlinks refused; agent tasks resolve it before
the task is recorded), and `bwrap` also refuses a workdir equal to/inside the session or a symlinked workdir/session directory. The
"session root unmounted" guarantee assumes the session directory is outside the bound workdir (the deployment's separate `/state` and
`/work`). The CLI's nested `LIMES_HOME=$work/.limes` layout is hidden with a fresh tmpfs instead of exposed: the whole home is hidden
when it is strictly inside the workdir and only `memory/`, `log/tasks/`, `skills/` and read-only catalogs are bound back in. When
`LIMES_HOME` is the workdir itself (the workdir cannot be hidden), every existing private host home tree — `sessions/`, `human/`,
`audit/`, `files/`, `uploads/`, `workspaces/`, `ephemeral/`, `mcp/`, `tools/` — is hidden with a fresh tmpfs, and existing host home
files `console.db`, `console.db-wal`, `console.db-shm` and `host-bridge.json` are replaced with a read-only `/dev/null` bind
(`--ro-bind /dev/null <path>`); the model's own files in the workdir (e.g. `keep.txt`) stay visible and writable. The current session's
`memory/`, `log/tasks/` and `skills/` are bound back inside the hidden `sessions/` tmpfs, and MCP catalog/skills read-only binds under
hidden trees still rebind; a home outside the workdir or a workdir inside the home needs no hiding. Residuals: hidden dirs appear as
empty mountpoints (contents hidden), root files outside the known private list remain workdir content, and entries in the workdir named
like those private trees/files are treated as host state and hidden, so a model file with one of those names is hidden too — keep
`LIMES_WORKDIR` separate from `LIMES_HOME` for a clean model tree; under the Freehand check the model's own workdir files remain and
host state is hidden regardless. `stdin` is `/dev/null`
(plain and batch), `timeout_s` defaults to 120 when unset (clamped to 1–86400; the default is not a fixed command policy), combined
output is capped at 1 MiB with `[output truncated at N bytes]`
then `[exit N]`, and a plain or batch timeout keeps the partial output plus `[killed after Ns timeout]` and exit 124; a **local**
background shell task that reaches its own `timeout_s` stays `Cancelled` on the wire (WIT has no timeout state), but the timeout is a
durable host fact: its log ends with `[killed after Ns timeout]`, the task ledger `log/tasks/index.jsonl` end event and journal
`task.finished` carry `"timed_out": true` when its own deadline fired (absent for an explicit cancel or person stop; replayed from the
ledger on resume; the terminal is observed through poll/wait/cancel/all — `task all` records terminal `task.finished` facts for every
terminal local or remote task it observes, through the same `journaled_tasks` seen set, so a listing-only model still leaves the
outcome in the journal, and a remote task observed through `task all` records status but never `timed_out`), distinguishing a timeout
from a cancel or person stop; the model still sees only the log marker and `Cancelled`
state, while the ledger/journal are host/person facts (the host records `timed_out` and makes no auto-retry/auto-cancel/stop decision;
Freehand: [architecture — Agent shell contract](architecture.md#agent-shell-contract)); a remote provider's timeout state/log is
provider-side (OpenSandbox maps exit 124 to `Done` and no host marker/`timed_out` is appended). Markers are appended without doubling a trailing newline or adding
a leading newline on empty output (`before` → `before\n[marker]`, `before\n` → `before\n[marker]`, empty → `[marker]`), so a timed-out
task log is `before-task-timeout` then `[killed after 1s timeout]` on the next line with no blank line; the same rule covers
plain/batch/watch, human and pattern stops. A shell task's log path is shown as
`$LIMES_SESSION_DIR/log/tasks/<id>.out` — the prompt says it is readable with a normal command in local sessions, while a remote
provider's path may be a URL (and `task all` prints a finished shell task's log line once, a finished agent task as
`$LIMES_SESSION_DIR/agents/agent-1`, and running/cancelled tasks with their log paths; an all-background batch lists both tasks);
`background:true` on an `exec` is a plain shell
task and `stop_on`/`hang_s`/`stream` with it, on a batch, on a task or on `done` are rejected with typed reasons rather than dropped
(watch fields are refused by presence, including `null`/`false`/empty), as are task `background`/`env`, a non-spawn task `workdir`
(`bad-workdir: workdir belongs on a task spawn, not on op <op>`), mixed background/foreground batches (`bad-batch-mix: a batch is
either all background or all foreground; mixed batches are rejected`; homogeneous all-background/all-foreground batches are accepted and
the prompt states the all-or-nothing rule factually), `done` extras (`bad-workdir`/`bad-env`/
`bad-background`/`bad-watch`), non-boolean `background` and non-string `workdir`; `background:null`/`workdir:null` count as absent, and
null stop fields on a single exec keep their typed rejections. A remote shell task's `workdir` is a **POSIX absolute sandbox path**:
trimmed, blank means absent, and anything not starting with `/` — relative or Windows-style `C:\work` — is refused (`a remote shell
task's workdir must be an absolute path in the sandbox`); it is passed as provider `cwd` with no local containment/creation, and remote
`$LIMES_WORKDIR`/`$LIMES_SESSION_DIR` may differ. Journal `task.requested` carries the requested `workdir` as null or a string (the `jq`
path is `.data.workdir`); the resolved actual directory is recorded in a local shell task's `exec_log` and in an agent task's child
command facts only when the child runs commands — `task.started` has no `workdir`, and a remote shell task's provider `cwd` is not
recorded. The closed contract and remaining edges are in
[operations](operations.md#what-one-command-is-agent-bash-basics-closed-2026-12-28) and
[limitations](limitations.md#runtime-loop-and-sandbox). `allow_shell: true` is required for `sources` and `project_id` (API clients), and the UI's Run commands toggle sets it only when
the person ticks it — attaching files or choosing a repository/project never ticks it, and Create is blocked with a hint until it is ticked (P0.1). A
tool-first session (`allow_shell: false`) cannot read sources through the five imports — it can still call MCP tools — so a create with sources or a
project is refused with `400` naming the grant rather than silently doing nothing. The launcher's recorded capability grant is aligned: `fsRead: true`
and `fsWrite = allow_shell` ([ADR 0017](adr/0017-tool-artifacts-and-toolhost.md) update), so a shell session's grant says it may write; that write
targets the ephemeral copy, not the seed or a host folder.

### Memory and context overflow

The model owns `memory/transcript.json`; the loop reads it fresh at the top of every turn and writes back what the model left, so the
model's edits win (the console's read model only reads it). There is no threshold compaction, automatic summariser or old-message
deletion. On a provider `context-overflow` the loop appends one factual `[harness]` note and sends the next request as a bounded view
(system + the most recent 8 messages) for that request only; the transcript keeps every message. If the bounded view overflows again,
the run exits 1 with `the model call failed: context-overflow` rather than deleting memory; the transcript still keeps every message
(including the early output and the one `[harness]` note), the recovery request omits the oldest messages, and no third request is made.
The model edits its own memory if it wants future calls smaller. Wire actions are canonical `exec`, `task` and `done`; `job` and
`subagent` remain accepted legacy aliases, and an unknown action is refused with `unknown-action: action must be exec, task or done,
got: <x>` (`retry` is the rejection envelope). Model/environment split:
[architecture — Freehand check (agent loop)](architecture.md#freehand-check-agent-loop).

### Limits and environment

| variable | default | what it bounds |
|---|---|---|
| `LIMES_MAX_UPLOAD_BYTES` | `33554432` (32 MiB) | one uploaded file / one staging blob (also one human file) |
| `LIMES_MAX_SESSION_SOURCE_BYTES` | `134217728` (128 MiB) | total source bytes per session, also staged total and human-file total |
| `LIMES_MAX_SOURCES` | `200` | sources per session / staged uploads / human files per session |
| `LIMES_MAX_ARTIFACT_BYTES` | `33554432` (32 MiB) | one artifact snapshot (outputs, pinned or declared) |
| `LIMES_MAX_ARTIFACTS` | `200` | artifact snapshots per session / declared manifest entries |
| `LIMES_UPLOAD_TTL_SECONDS` | `3600` | staging lifetime before the TTL sweep removes it |
| `LIMES_MAX_PREVIEW_BYTES` | `2097152` (2 MiB) | inline preview |
| `LIMES_MAX_TREE_ENTRIES` | `2000` | workspace tree entries |
| `LIMES_MAX_TREE_DEPTH` | `8` | workspace tree depth |

Human files share the source limits (no separate variable). The `outputs/artifacts.json` manifest has a fixed 256 KiB cap and `LIMES_MAX_ARTIFACTS`
entries. Repository/project sessions use the same `FileLimits` (`LIMES_MAX_SESSION_SOURCE_BYTES` caps the whole seed including `.git`) with fixed
bounds: repo URL 1–2048 bytes, ref 200, push branch 200, project name 1–100, project instructions 16,384 bytes, clone/push timeout 120 s each; no
separate Git limit variable. `git` is a console-image control-plane dependency (agent image unchanged). The nine values are positive integers; a bad
value is a `FileLimits` parse error naming the variable; `start` forwards them when set, `serve`/K8s read the console environment; `tools/limes-launcher up`
(Windows/Kiri and macOS) forwards the same optional set, plus `LIMES_PERSON_LABEL`, `LIMES_TOOLHOST_IMAGE`, `LIMES_LAUNCHER_USER`, fixed
`LIMES_AUDIT_FILE=/state/audit/usage.jsonl` and `LIMES_LAUNCHER_SELINUX=off` ([kiri-local.md](kiri-local.md)).

**Host bridge limits (P2)** are separate and read by the bridge process, not the console: `LIMES_HOST_BRIDGE_MAX_FILES` (default `200`),
`LIMES_HOST_BRIDGE_MAX_BYTES` (`134217728`, 128 MiB), `LIMES_HOST_BRIDGE_MAX_FILE_BYTES` (`33554432`, 32 MiB); they bound the snapshot walk (grant
over a limit is `413` before bytes move) and the per-file snapshot read/export write (32 MiB); `LIMES_HOST_BRIDGE_PICKER` selects the host-owned
picker. `start`/`up` pass the picker and limit variables to the bridge child; the console's `FileLimits` still apply, so the stricter applies.
Workspace downloads are capped at `max(256 MiB, LIMES_MAX_UPLOAD_BYTES)`; source and artifact downloads at 512 MiB; diff reads at 16 MiB; a relative
path has at most 16 segments, 255 bytes per segment and 1024 bytes total. The tree skips `.git`, `target`, `node_modules`, `_build`, `.mooncakes`,
`__pycache__` and `.jj` and never follows symlinks.

### API routes

All routes require the console bearer token and keep auth-before-404/405; `GET`/`HEAD` for reads, `POST /api/uploads` allows `POST` only, and `PUT` is
allowed only for upload content.

| method and path | purpose |
|---|---|
| `POST /api/uploads` | Begin staging: `{name, size, sha256?}` → `201 {upload_id, name, size, expires_at}` |
| `PUT /api/uploads/{id}/content` | Stream raw bytes (`application/octet-stream` or absent) into staging → `200 {upload_id, name, size, bytes, state, sha256, created_at, expires_at}`; 413 over the limit, 415 for another content type, 409 when already complete, 404 unknown id |
| `DELETE /api/uploads/{id}` | Drop a staged upload (idempotent; only staging) → `204` empty |
| `POST /api/sessions` | Existing body + optional `sources` (`upload` or one `{kind:"git",url,ref?}`) or `project_id`; one source mode only; repository/project creation requires `allow_shell: true` and the files capability; unknown project → 400; optional `provider` names an enabled provider to write as the session's override **before launch** (unknown 404, disabled 409, blank 400; the override is removed again if the start fails; audits `provider_update` with the session id); audit `attach` (and `project_id` in the launch record) |
| `GET /api/projects` | `{projects:[{id,name,repo_url,ref?,instructions,created_at,updated_at}]}` (newest first) |
| `POST /api/projects` | Create `{name, repo_url, ref?, instructions?}` → 201 `{project}`; audits `project_create` |
| `GET /api/projects/{id}` | `{project}`; 404 for an unknown id |
| `PUT /api/projects/{id}` | Full replace (same body) → 200 `{project}`; audits `project_update` |
| `DELETE /api/projects/{id}` | Delete only the project row → 204; audits `project_delete` |
| `GET /api/sessions/{id}/export/patch` | HEAD too: `workspace.diff` as `text/plain; charset=utf-8` attachment `limes-<id>.patch`, `nosniff`; 404 only before the host has written the diff, **200 with an empty body** (empty attachment) for a finished no-change session, 413 over the 16 MiB diff read bound; unaudited |
| `POST /api/sessions/{id}/push` | Person action `{branch?}` → 200 `{session, branch, commit, pushed:true}`; 409 no repo/running/missing work copy/no changes (creates no remote branch)/remote failure, 400 bad body/branch, 500 missing git/token-file/internal failure; audits `git_push` |
| `GET /api/sessions/{id}/human-files` | `{session, files}` from `console.db` (`human_files`; each item `{id, name, path, bytes, sha256, created_at}`, `path` = `/human/files/<name>`); unaudited |
| `POST /api/sessions/{id}/human-files` | Attach `{upload_id}` to a running session: `201 {file}`; 409 not running/conflict, 413 too large, 400 bad upload/path, 400 files off, 501 human channel unavailable on K8s; audited as `human_file` |
| `GET /api/sessions/{id}/sources` | `{session, sources}` from `console.db` (`sources` table; no bytes); a Git entry adds `url`, `ref?`, `commit` and has `path:""`, `bytes:0`, `sha256:""` |
| `GET /api/sessions/{id}/sources/{sid}/content` | Download an uploaded source (attachment; not audited); a Git source is 400 (`… is a git repository, not a downloadable file`) |
| `GET /api/sessions/{id}/workspace` | `{session, root, running, diff, entries, skipped, truncated}` (`root` is `work`/`seed`) |
| `GET /api/sessions/{id}/workspace/file?path=…[&download=1]` | Preview or download one workspace file |
| `GET /api/sessions/{id}/diff` | `workspace.diff` as `text/plain; charset=utf-8`; 404 JSON only before the host has written it; 200 with an empty body for a finished no-change session |
| `GET /api/sessions/{id}/journal` | Read-only durable facts (ADR 0037): GET only (other verbs incl. `HEAD` → 405 `Allow: GET`); auth 401 before 404/405; malformed/traversal id 400; unknown session 404 identical to `/events`; launch-only record 200 `{available:false}`. Returns `{session, available, events, summary, checkpoint, warnings}` — newest 200 valid journal events (`events_truncated` when bounded), summary/checkpoint over the whole journal, hash-chain state, `unknown` starts, waits/task counts, checkpoint `verified`/`stale`/`missing`/`invalid` (lagging checkpoint stays `verified` + `events_after_checkpoint`; ahead is `stale`), warnings. No writes, repair, audit row or advice; token holder only (no model route) |
| `GET /api/sessions/{id}/artifacts` | `{session, artifacts}`; snapshots `outputs/` lazily when the session is not running |
| `POST /api/sessions/{id}/artifacts` | Pin `{path, title?}`: 201 `{artifact, created:true}`, 200 `{artifact, created:false}` |
| `GET /api/sessions/{id}/artifacts/{aid}` | Download an artifact (attachment; GET audited as `artifact_download`, HEAD not audited) |
| `GET /api/sessions/{id}/artifacts/{aid}/preview` | Safe preview (415 unsupported, 413 too large; not audited) |
| `GET /api/host` | `{"files": <bool>, "host_bridge": null}` or, when the local host bridge is running, `{"files": <bool>, "host_bridge": {"url":"http://127.0.0.1:<port>","token":"<64hex>"}}`; K8s/remote/no-env is `null` (P2) |
| `GET,POST /api/providers`; `PUT,DELETE /api/providers/{name}`; `POST /api/providers/{name}/default`; `GET,PUT /api/sessions/{id}/provider` | Person provider registry: list/create (201)/update/delete (204)/set default/per-session override (read/set/clear); inline `credential:{label?,value}` or `credential_ref`, mutually exclusive; never returns a secret; audits `provider_create`/`update`/`delete` |
| `GET,POST /api/mcp-servers`; `PUT,DELETE /api/mcp-servers/{name}` | Person MCP server registry: `tools` optional/`[]` allowed, optional `artifact`, allowlist `sessions`, inline credential or `credential_ref`; reserved names refused; create/update make no network probe; audits `mcp_server_create`/`update`/`delete` |
| `POST /api/mcp-servers/{name}/discover` | Person-triggered discovery: bounded `initialize` → `tools/list` (JSON/SSE, pages) with the stored credential; saves tools → 200 `{server, discovered}`; 400 missing credential, 404 unknown, 409 concurrent URL/auth/credential change, 502 upstream/protocol, 500 credential-read/DB/save; failures keep the old tools; audits `mcp_server_update` (ok, including 404/DB-read false) |
| `GET,POST /api/secrets`; `DELETE /api/secrets/{id}` | Write-only secret store: list metadata only plus `available`/`problem`; create `{kind,label,value}` → 201 metadata; delete 204, 409 while referenced; audits `secret_set`/`delete` with target detail |
| `GET,HEAD /api/audit` | Schema-v6 audit read API (ADR 0036): newest first, `limit` default 100/max 500, exclusive `before` seq cursor; events carry `detail` with the target name/id (`source:"discover"` for MCP discovery); never a secret value |
| `GET,HEAD /api/outbox` | ADR 0037 Phase 4a/4b derived-projection outbox facts (schema v7, two actions: `refresh_mcp_catalogs` → `mcp/catalogs`, `sync_tool_active` → `tools/active`): newest-first `{summary:{pending,failed,done}, status, limit, rows:[{id,created_at,fact_kind,fact_id,action,target,attempts,status,last_error,detail}]}`; `status` default `open` (`open`/`pending`/`failed`/`done`/`all`), `limit` default 50/max 200 (400 invalid); `summary` covers every status; `detail` parsed tolerantly; reads only, no audit row, no model route |
| `POST /api/outbox/reconcile` | Strictly person-triggered reconciler: bounded open-row batch (oldest first; `limit` default 20/max 100, 400 invalid), grouped by action (the handler key), runs each group's handler at most once per batch in first-appearance action order (rows within a group are id order) — `refresh_mcp_catalogs` materializes the derived MCP catalogs, `sync_tool_active` loads DB active tools and syncs the derived active dirs under the process-local `tool_active_lock` — marks only that group's ids done/failed, unknown actions fail with the factual `no reconciler handler for outbox action "<action>"` and remain failed for later passes (no head-of-line guarantee for manually seeded rows); 200 facts `{processed, done, failed, summary, results:[…]}` even when rows failed — only outbox-table read/mark/summary errors are 500, while an effective-control/registry load failure, active-tool load/sync failure, catalog write failure or unknown action is a failed fact with 200; idempotent for the produced actions; no audit row, no fact/policy/enablement/grant/toolhost/session/launch change, no toolhost start/stop, no task/tool/LLM retry |
| `GET /api/skills`; `POST /api/skills/import`; `PUT /api/skills/{name}`; `DELETE /api/skills/{name}` | Git-imported skills: list; import `{url, ref?, name?}` (`name` selects one skill by frontmatter name) → 201 `{imported, skills}` (preflight + rollback; re-import replaces/re-enables); `PUT {enabled}` moves bytes between `<name>` and `.disabled-<name>`, returns `{skill}`; delete removes row + bytes atomically (staged, restore on DB failure); audits `skill_import`/`skill_update`/`skill_delete` |
| `GET /api/toolhost`; `POST /api/toolhost/start|stop|restart` | Managed local toolhost / external override: `{mode,url,image,status,detail,updated_at}`; actions return the same object (200 even for a soft `failed`/`unsupported` with `detail`); audits `toolhost_start`/`stop`/`restart` |

Validation errors are `400`; missing sessions, sources, artifacts, human files, files, diffs and projects are `404`; duplicates/conflicts (source
names, human-file names, count limits, completed upload, not-running human-file attach, push conflicts) are `409`; byte limits `413`; unsupported
preview `415`. IDs are `up_`/`src_`/`art_`/`hf_`/`prj_` + 24 lowercase hex; a malformed session/upload/source/artifact/human-file id is `400` (project item routes look the id up and answer `404` for unknown or malformed ids, including `prj_missing`); `created_at`, `expires_at` and tree `mtime` are
Unix seconds. See [the console](../console/README.md#session-files-uploads-sources-artifacts) for the contract and
[operations](operations.md#session-files-and-outputs) for audit actions and storage.

### Storage layout, retention and deletion

```text
<home>/
  console.db (+ -wal, -shm)           SQLite WAL (schema v7): launches, idempotency,
                                      console_audit (25 actions), file_sessions/sources/artifacts
                                      metadata, human_files metadata, projects, tools/tool_builds/
                                      capability_grants/control_events, providers/provider_sessions,
                                      mcp_servers/mcp_server_sessions, skills, secrets metadata,
                                      toolhost, outbox (ADR 0037 Phase 4a/4b: refresh_mcp_catalogs
                                      for derived MCP catalogs, sync_tool_active for derived tool
                                      active dirs; never pruned yet)
                                      (host-owned, 0600; never secret values)
  host-bridge.json                    local host bridge pid/state (P2; host-owned, 0600,
                                      {pid,url,origins,started_at}; never the token; no folder
                                      paths or grants; written by start/up, removed by down)
  tools/candidates/<tl_id>/            proposed tool manifest + entry (host-owned)
  tools/active/<name>/                 materialized active DB tools (toolhost reads read-only)
  tools/state/idempotency.json         managed toolhost idempotency facts (started/finished/unknown;
                                       mounted read-write at /state in the toolhost container;
                                       host-owned, never in console.db)
  skills/<name>/                       Git-imported skill bytes (host-owned; mounted read-only at
  skills/.disabled-<name>/             Disabled skill bytes (hidden; skipped by the host scan)
                                       /skills in local/socket sessions; read-only index per run)
  launches.jsonl.imported             legacy import input (only after a one-time import)
  console-audit.jsonl.imported        legacy import input
  uploads/<upload-id>/meta.json       staging metadata (state pending|complete, size, sha256, expires_at)
  uploads/<upload-id>/blob            staged bytes (append-only while pending)
  files/<session>/artifacts/<artifact-id>/<relpath>   snapshot blobs (host-owned)
  files/<session>/{sources,artifacts}.json.imported   legacy metadata (inert after import)
  human/<session>/inbox.jsonl         the human channel (messages)
  human/<session>/files/<relpath>     human files (0644 in 0755 dirs, readable by the agent at
                                      /human/files/…; read-only mount; not private/secret)
  human/<session>/project.md          P1b project instructions (0644 in 0755 dirs; read-only
                                      at /human/project.md in the agent when the human claim is
                                      shared; person-authored, not prompt-injected; on the
                                      human claim on K8s when configured)
  sessions/<session>/                 the session record (`meta.json`, memory, logs, exec, human)
  workspaces/<session>/sources/<relpath>                 materialized read-only upload seed
  workspaces/<session>/<repo files> + .git/               cloned Git seed (repo mode; `.git`
                                                          copied to the work copy but excluded
                                                          from workspace.diff)
  ephemeral/<session>/work/                              working copy (agent rw, retention-pruned;
                                                          P1b push commits/pushes from here)
  ephemeral/<session>/workspace.diff                     host-written diff
```

The config dir (outside `<home>`) holds `config.json`, the console-owned `secrets/` store (`0600` files in a `0700` dir) and optional **`git.token`**
(`0600`) for Git-over-HTTPS remotes and skill import; none of it is in the state root, DB, sources or a session. File metadata (`file_sessions`,
`sources`, `artifacts`, `human_files`, `projects`) and the registry rows (`providers`, `mcp_servers`, `skills`, `secrets` metadata, `toolhost`) are in
`console.db`; secret values in the secret store; snapshot bytes in `files/<session>/`; skill bytes in `skills/`; repo bytes (with `.git`) in the seed;
human bytes and `project.md` on the human channel; session records stay model-writable under `sessions/<id>/`. Host-owned vs agent-readable boundaries, K8s claims and write ownership:
[architecture](architecture.md#session-files-sources-workspace-artifacts).

`DELETE /api/sessions/{id}` removes containers/Pods and keeps the files (seed including a repo and `.git`, snapshots, human files, `project.md`) and
DB rows; `DELETE /api/projects/{id}` deletes only the project row (existing sessions keep their repo, seed, `project_id` and `project.md`; remote
branches untouched). The **Retention** view shows the report (`GET /api/retention`) and runs the two-step confirmed prune (`POST /api/retention/prune`); the sweep is `console/durable/retention.mbt`, run at startup and every 6 hours from `console/src` and on request through the API. **Retention prunes only `ephemeral/`** — sources, artifacts, human files and project files are not pruned; upload staging is
TTL-swept or deleted via `DELETE /api/uploads/{id}`. Automated pruning and human-file delete are future work. Back up `console.db` (`.backup`/`VACUUM
INTO`, or stop and copy DB + `-wal`/`-shm`), `files/`, `workspaces/`, `human/` and `sessions/`; on K8s: the console's own `/state` PVC, the human
claim (`limes-human-channels`) and the shared session-records claim. Pushed branches and `git.token` are separate; a `human_files` row without bytes
(or the reverse) is dangling. Retention, deletion, backup and single-person visibility detail:
[operations](operations.md#session-files-and-outputs).

### Kubernetes and `GET /api/host`

Kubernetes storage, claims and mounts are detailed in [architecture](architecture.md#kubernetes) and [k8s/README.md](../k8s/README.md). K8s
toolhost lifecycle and skill delivery remain **out of scope** (ADR 0035): the toolhost example and skills ConfigMap keep their prior shape. K8s
**does** support console provider leasing (no key Secret needed; setting the internal URL/token pair auto-enables leasing and a still-configured key Secret is ignored with a startup warning) and wires the console secret store as the `limes-console-secrets` RWO PVC at `/config/secrets` (`LIMES_CONSOLE_SECRETS_DIR`), owned/chmodded for uid 1000 by the `limes-console-secrets-perms` init container. The requirements: **`LIMES_LAUNCHER_STATE_PVC`** is the shared session-records claim for file sources and P1b repo seeds (console mounts it at
`/state/workspaces` and `/state/ephemeral`; Pod `/work` from `subPath: workspaces/<session>`, read-only); `console.db` (+`-wal`/`-shm`) and snapshots
stay on the console's own `limes-console-state` PVC; human files and `project.md` use the human claim (`limes-human-channels`,
`LIMES_LAUNCHER_HUMAN_PVC`), read-only at `/human` in the Pod — without it messages and human-file attach are `501` (`human_claim` missing/mismatched)
while a project session starts but the Pod cannot see `project.md` (no separate refusal); `git` is in the console image and gets its token from a
Secret file/env or `/config/git.token`; the DB needs a local POSIX filesystem, so K8s is single-node for it in Phase 1 (multi-node/HA is Phase 3 of
ADR 0032); multi-node clusters need an RWX storage class for the session-records claim (single-node overlays use hostPath).

The authenticated `GET /api/host` reports `{"files": <bool>, "host_bridge": null}` on Kubernetes (and remote consoles). `files` is true for the socket
launcher and for Kubernetes with `LIMES_LAUNCHER_STATE_PVC`; without the claim (`deploy/console.yaml` default) it is false, the UI hides the file
controls, and uploads or a create with sources, a repository or a project are refused with 400 instead of writing a seed the Pod cannot see. The
legacy local launcher also reports `files: false` and refuses with 400; the read-only `LIMES_LAUNCHER=none` console keeps its **501** for `POST
/api/sessions` (its read-only check runs before JSON parsing), while uploads are still 400. **`host_bridge` is non-null only on a local host entry**
(Linux `start`, Windows/Kiri and macOS `up`); Kubernetes, remote consoles and `serve` without bridge env return `null`, and no K8s manifest, Secret, env or volume is
added for the bridge. The bridge is **not** a host mount or live sync: the console container mounts only `/state`, `/config`, `/config/secrets`
(local) and the runtime socket; on K8s the secret store is the `limes-console-secrets` PVC (the store is never mounted into a session Pod), and skill bytes come from the existing ConfigMap path.

### What is not in P0/P1a/P1b/P2

- **No host mount, live sync or arbitrary path access.** Local folders enter only through the P2 bridge's native picker as an uploaded snapshot, or as
  uploaded files / one repository clone; the browser cannot name a folder path, K8s/remote consoles have no bridge (`host_bridge: null`), and the bridge
  copies in/out — no mount, live sync, mid-session source change or persisted folder path. See [the P2
  section](#the-local-host-bridge-p2-open-a-folder--save-to-folder) and [Limitations](limitations.md#local-host-bridge-p2).
- **No connectors** (P3). Sources accept uploads, one Git repository (`https`/`http`/`file`) or a project; **SSH remotes**, other schemes, a Git token
  in the URL and multi-repository or mixed upload+repo sessions are refused.
- **No PR creation, `gh`/provider APIs, GitHub App auth, force push or base-branch selection.** Push is a person action to `HEAD:refs/heads/<branch>`
  (default `limes/<session>`) on the session's repo remote; a zip artifact bundle is future; `workspace.diff` is the patch export, not `git
  format-patch`.
- **No live shared project checkout or project snapshot:** a Project is a repo+ref+instructions template; every session clones its own seed and copies
  `project.md`; deleting a project leaves existing sessions untouched.
- **No mid-session source changes**, archive extraction or multipart parser: files upload one by one through the two-step API and sources are fixed at
  creation; human files are not sources, need a running session, cannot overwrite or be deleted in P1a, and do not touch the source list or seed.
- **No MCP `record_artifact` call and no automatic curation.** Model-declared artifacts are the optional model-written `outputs/artifacts.json`; a
  tool-call form or workspace-files MCP capability remains future. Tool-first sessions cannot read human files, `project.md` or sources; a shell session
  reads them through `work.execute`.
- **Narrow previews** (text + raster images) and **no automated pruning** of sources, artifacts, human files or repo seeds;
  [limitations](limitations.md) has the full list.

## Console state store: SQLite WAL

Since **2026-12-21** (Phase 1 of [ADR 0032](adr/0032-sqlite-wal-control-plane-store.md)) the console's structured control-plane facts live in one
SQLite database, `<home>/console.db`, not in JSON/JSONL files:

| data | where |
|---|---|
| launch records, newest launch per session, `request_id` idempotency, quota/retention inputs | `console.db` → `launches` (append-only; `record_json` is the exact record) |
| console audit (25 actions: the eleven session/file actions launch/stop/message/`attach`/`artifact_pin`/`artifact_download`/`human_file`/`git_push`/`project_create`/`project_update`/`project_delete`, plus `provider_create`/`update`/`delete`, `mcp_server_create`/`update`/`delete`, `skill_import`/`update`/`delete`, `secret_set`/`delete`, `toolhost_start`/`stop`/`restart`) | `console.db` → `console_audit` (append-only; never a secret value) |
| attached-source, human-file, project and artifact metadata | `console.db` → `file_sessions`, `sources` (Git rows carry `url`/`ref`/`commit`), `projects`, `human_files`, `artifacts` (`from` ∈ `outputs`/`pinned`/`declared`) |
| artifact snapshot bytes | files: `<home>/files/<session>/artifacts/<artifact-id>/<relpath>` |
| human-file bytes | files on the human channel: `<home>/human/<session>/files/<relpath>` (dirs `0755`, files `0644`; readable at `/human/files/…` even for a different uid; read-only mount; not private/secret) |
| project instructions (P1b) | files on the human channel: `<home>/human/<session>/project.md` (person-authored; read-only at `/human/project.md` when the human claim is shared; on the human claim on K8s when configured; not a DB blob) |
| repository seed bytes (P1b) | files: `<home>/workspaces/<session>/` including `.git` (not a DB blob; the source row records only URL/ref/resolved commit) |
| tool sedimentation (ADR 0033 Phase 1) | `console.db` → `tools`, `tool_builds`, `capability_grants`, `control_events` (append-only; separate from `console_audit`); artifact bytes/manifests in files: `<home>/tools/candidates/<tl_id>/` (authoritative bytes, written at proposal) and `<home>/tools/active/<name>/` (derived, outbox-backed `sync_tool_active` projection synced by `console/durable/tools.mbt` at activation/revoke/startup/reconcile boundaries from DB active tools + candidates; read-only for the toolhost; last-good preserved on per-tool failure; a stale revoked dir can persist if removal keeps failing) |
| person registries (ADR 0035) | `console.db` → `providers` (+ `provider_sessions`), `mcp_servers` (+ `mcp_server_sessions`), `skills` (metadata + commit + manifest SHA-256), `secrets` (metadata + fingerprint only), singleton `toolhost`; secret values are files in the console secret store `<secrets_dir>/<sec_…>` (local `/config/secrets`); imported skill bytes are files under `<home>/skills/<name>/` (enabled) and hidden `<home>/skills/.disabled-<name>/` (disabled) |
| MCP catalogs | files: global `<home>/mcp/catalog.json` and per-session `<home>/mcp/catalogs/<session>.json` (derived from DB `mcp_servers` + active DB tools + `limes_control`; written by `console/durable/mcp_catalog.mbt` behind core's `McpCatalogSink`; the gateway's lease/policy is authoritative); outbox-backed since wave 4 (an open `refresh_mcp_catalogs` row forces an actual idempotent write) |
| derived-projection outbox rows (ADR 0037 Phase 4a/4b) | `console.db` → `outbox` (schema v7; `fact_kind`/`fact_id`, `action`/`target`, `attempts`, `status` pending/done/failed, bounded `last_error`, fixed `detail_json`; never a secret/credential/value/argv; rows are not deleted/pruned yet); read through `GET,HEAD /api/outbox`, consumed by `POST /api/outbox/reconcile` and the explicit MCP/tool/toolhost boundaries; **two** derived projections are outbox-backed: MCP catalogs (`refresh_mcp_catalogs`) and tool active dirs (`sync_tool_active`) |
| provider/MCP credentials | files only: `<secrets_dir>/<sec_<24hex>>` (`0600`, dir `0700`, outside `<home>` by default); owned solely by `console/durable/secrets.mbt` (read/health through core's `SecretReadPort`; write/delete only from the person-authenticated registry API); `console/launcher/secrets.mbt` is removed; DB/audit/catalogs hold only `credential_ref` ids |
| everything else | files (see [Data, sessions and stopping](#data-sessions-and-stopping)) |

`console/db` reaches SQLite through `moonbit-community/sqlite3@0.2.5` (Apache-2.0; SQLite 3.49.1; native+wasm; transitive `moonbitlang/async`,
declared 0.22.7 / resolved 0.22.11), statically linked; its `ffi.mbt` wraps `@sqlite3` with two libc externs (`chmod`, `rename`). Library,
write-ownership and tradeoff detail: [architecture](architecture.md#storage-and-trust-domains-sqlite-wal-plus-files), [limitations](limitations.md),
[ADR 0032](adr/0032-sqlite-wal-control-plane-store.md).

`console.db` is created `0600` under `<home>` with `console.db-wal`/`-shm` beside it. On every open the console sets `journal_mode=WAL` (verified; a
filesystem that refuses WAL is a clear error, no fallback), `synchronous=FULL`, `foreign_keys=ON`, `busy_timeout=5000` and `wal_autocheckpoint=1000`.
`launches`, `console_audit` and `control_events` have append-only triggers; file-facts rows are replaced transactionally, `human_files` inserted per
attach, project rows created/updated/deleted, Git source rows saved once, tool proposals/builds/grants/control events written transactionally (one
live name, unique `(name, version)`, one live grant per tool, scope/session checks), and registry rows created/updated/deleted with foreign keys
(`credential_ref` → `secrets(id)` `ON DELETE RESTRICT`, one default provider via a partial unique index, per-session overrides/allowlists
`ON DELETE CASCADE`, singleton `toolhost`, and the schema-v7 outbox). Schema is `PRAGMA user_version = 7`: **v2** added `human_files` and widened `artifacts.from` to
`declared`; **v3** added nullable `sources.url/ref/commit`, rebuilt `file_sessions` for mode `repo`, and created `projects`; **v4** added `tools`,
`tool_builds`, `capability_grants`, `control_events`; **v5** adds `providers`, `provider_sessions`, `mcp_servers`, `mcp_server_sessions`, `skills`,
`secrets` and `toolhost`; **v6** (ADR 0036) adds `console_audit.detail` (`TEXT NOT NULL DEFAULT ''`; existing rows `''`, append-only triggers kept) and
`GET,HEAD /api/audit` reads it; **v7** (ADR 0037 Phase 4a/4b) adds the `outbox` table and its `(status, id)` index (existing tables/rows/triggers
untouched; outbox starts empty; never pruned yet; wave 6 adds two action values with no schema/migration change). A v1–v6 DB migrates on first open with rows preserved (legacy rows get `NULL` Git columns; v3→v4 and v4→v5 start the new
tables empty — there is no import from the removed file-based registry files); a fresh DB ends at v7; an older console refuses a v7 DB (no downgrade), while wave 6 adds no schema bump: an older wave-5 v7 console opens the same DB but treats `sync_tool_active` as an unknown action failed fact and does not maintain active dirs (no data loss).
`request_id` is not unique (stop copies repeat it; replay uses the newest row). Per-table schema: [operations: Console state
store](operations.md#console-state-store-sqlite-wal).

### Storage layers and ownership (ADR 0037)

[ADR 0037](adr/0037-durable-and-sqlite-layers.md) sets the **target** layering and the one-writer-per-fact rule behind these stores (core now holds three composition-installed ports — `ConsoleAuditSink`, `McpCatalogSink`, `SecretReadPort` — and does no filesystem I/O; `console/server` calls `console/repo`/`console/durable` and `console/launcher` calls `console/repo` directly):
interfaces → core/ports → durable adapter (`console/durable`), repository layer (`console/repo`), SQLite adapter (`console/db`), runtime
adapter (`console/launcher`); the host, gateway and toolhost own their durable facts (`journal.jsonl`/`checkpoints/`, `audit/usage.jsonl`,
the managed toolhost's `tools/state/idempotency.json`).

- **Phase 1:** `console/core` production code does not import `console/db` (core domain records + an audit sink port installed at
  composition); console continuation calls the host's `--resume` (the host builds the factual briefing and the new message is the task);
  the managed toolhost mounts `<home>/tools/state` at `/state` as above.
- **Phase 2 read model (2026-12-27):** `console/durable` reads the host's journal/checkpoint/transcript read-only and backs
  `GET /api/sessions/{id}/journal` (facts only: events, summary, checkpoint state, warnings; no writes, repair, advice or audit row; see
  [API routes](#api-routes)). **Still pending:** no journal UI; the **remaining main** file/blob store stays in `console/launcher`
  (wave 5 moves the secret store and tool artifact store, below).
- **Phase 3 repository layer (2026-12-27):** `console/repo` owns control-plane persistence and domain records; `console/server` and
  `console/launcher` have **0** direct `@db` references (was 131/28), and `@db` appears only in `console/db` and `console/repo`;
  `scripts/check-console-layers.sh` (in `just check`, **7** `ok` lines, **94** production files / 8 manifests after wave 5's net −1;
  95 after wave 4's three outbox files; 92 at wave 3) gates this with 0/0
  ceilings, keeps core/durable off both and enforces core's no-`@fs` rule.
- **Phase 3 core filesystem closure (2026-12-27):** production `console/core` is filesystem-free (policy/validation/records + the three
  ports); `console/durable` owns the file adapters and imports no core — `retention.mbt` (only old `ephemeral/` copies; startup/timer via
  `console/src` and the API), `usage_ledger.mbt` (read; core keeps the pure sum; server composes), `mcp_catalog.mbt` (`<home>/mcp`
  catalogs through the port) and `secrets.mbt` (read/health through the port; write/delete moved here in wave 5, below). At wave 3 the
  security gate allowed durable writes only for `retention.mbt` and `mcp_catalog.mbt`; wave 5 widens it to
  `console/durable/{retention,mcp_catalog,secrets,tools}.mbt` and scans both `@fs.` and `@afs.` writes.
- **Phase 4 first vertical slice (2026-12-27, wave 4; wave 6 below adds the second projection `sync_tool_active` and DB-first revoke):** schema **v7** adds the `outbox` table and the explicit, person-triggered reconciler
  for **derived MCP catalog projections** (only catalogs at wave 4). MCP server, allowlist, active-tool and toolhost mutations enqueue one `refresh_mcp_catalogs`
  row in the same SQLite transaction as the fact (upserts, allowlist re-sets and toolhost saves enqueue conservatively even when stored
  values are unchanged; missing deletes or rolled-back transactions enqueue nothing; a failed server request can leave a pending row from an
  intermediate write, resolved at the next boundary); explicit boundaries materialize the catalogs when the effective control changes **or**
  an open row exists (an enqueued change always gets an actual idempotent write; the global and per-session writes are both attempted and
  joined, so a partial failure is possible — catalogs are non-authoritative and the next boundary or person reconcile repairs them; no
  atomic rollback across catalog files is claimed). `GET,HEAD /api/outbox` exposes the facts and `POST /api/outbox/reconcile` drains a
  bounded open batch (`refresh_mcp_catalogs` materialized once; unknown actions fail with a factual message and remain failed for later
  passes; only outbox-table read/mark/summary errors are `500`, while an effective-control/registry load failure, catalog write failure or
  unknown action is a failed fact with `200`; idempotent for the produced action). A fresh home records one `toolhost` row at startup which
  startup refresh marks done; startup is an existing explicit boundary that materializes the catalogs and may resolve open refresh rows (a
  failed row becomes failed; a later startup with the blocker gone marks it done), then reports remaining pending/failed rows by a
  **warning only**. There is no background loop, no automatic reconciler and no UI panel. Rows are never deleted/pruned. The reconciler
  writes only derived catalogs and changes no DB facts, grants, enablement, policy, sessions, toolhost state or launches; it never retries
  a task, tool call, LLM request or session, never reads the journal/checkpoint and never auto-adopts/repairs/resumes. No outbox row or
  `last_error` is exposed through a model route, prompt, tool, capability or catalog; the outbox API is person-token only and adds no new
  mount — locally the agent gets `<home>` read-only at `/state`, and `console.db` is `0600` there, so its readability follows the existing
  uid/permissions and mount boundary (ADR 0032); `last_error` is bounded factual text (≤1000 code units) that may name the failed catalog
  path, never a secret/credential/value/argv, and is visible only to the person-token API/console log. Details:
  [mcp.md](mcp.md#derived-projections-outbox-and-reconciler-adr-0037-phase-4a4b),
  [operations](operations.md#console-state-store-sqlite-wal), [verification](verification.md).
- **Phase 2a — secret store + tool artifact store move to durable (2026-12-28, wave 5):** `console/durable/secrets.mbt` is
  now the sole producer of secret-value reads and writes (existing sync `secret_health`/`secret_read_sync` mapped onto core's
  `SecretReadPort` plus moved `secret_id_prefix`/`secret_id_length`/`is_secret_id`/`secret_write`/`secret_delete`; async `@afs`,
  sync read/health on `x/fs`; exact bytes, `0600` temp + atomic rename, dir `0700`, invalid-id/symlink/non-dir refusals,
  idempotent delete unlinking symlinks; no secret value in errors, and the stable missing/invalid-id/symlink/non-regular/no-dir
  errors omit the secret-file path — some underlying `x/fs` errors on read/write/chmod/rename/delete may include the operation
  path, and secret-directory setup errors quote `<secrets_dir>`). `console/launcher/secrets.mbt` and its tests are deleted and the
  launcher's unused async `secret_read` is gone; `console/server/registries.mbt` calls `@durable` for the moved functions. The tool
  artifact store + manifest validation moved from `console/launcher/tools.mbt` to `console/durable/tools.mbt` (same public
  API/type/constant names, behavior, error text, `0755`/`0644` modes and `<home>/tools/` layout); `console/server/tool_control.mbt`
  and `mcp_registry.mbt` call `@durable`, and launcher `toolhost_wbtest.mbt` imports durable test-only. Production durable imports no
  core/repo, does no DB work and spawns nothing (`async/process` is test-only for `stat -c %a` checks). No schema/API/route/audit/WIT
  change; 10 tests move (launcher **146**, durable **37**; MoonBit **831**, shell **1931** unchanged at
  wave 5; the later Windows-safe test port adds 2 launcher skill-symlink tests → launcher 148 /
  MoonBit 833). **Freehand:** durable is the
  only production secret-value reader/writer (writes only from the person-authenticated registry API; reads only via core's
  `SecretReadPort`/person-triggered discovery; never DB/audit/logs/argv/catalog/errors; no new route; the model can't call it), and
  tool candidates/active are host-owned derived files written only at explicit validated proposal/activation/revoke boundaries (the
  model cannot write the store; the toolhost reads `active/` read-only; no auto-capture/auto-grant/auto-activation change;
  validation/digest/size/symlink checks are environment facts; capability policy/grants stay server/core; at wave 5 active dirs were **not
  outbox-backed** — wave 6 adds the `sync_tool_active` projection below).
- **Phase 4b — tool active-directory outbox + DB-first revoke (2026-12-28, wave 6):** the second outbox-backed projection is the derived
  `<home>/tools/active/` set (`sync_tool_active`, target `tools/active`; new constants `outbox_action_sync_tool_active`/`outbox_target_tool_active`
  in `console/db` and `console/repo`; schema stays **v7**, no table/index/migration change). `activate_tool` and `revoke_tool` enqueue **two rows
  each in one transaction** — `refresh_mcp_catalogs` first (lower id), then `sync_tool_active`, same `created_at`/reason; failure of either
  insert rolls the tool/grant/revocation and both rows back; the other four mutations still enqueue one refresh row; a missing/failed/rolled-back
  mutation enqueues nothing. `console/durable/tools.mbt` adds `read_tool_candidate_artifact` (validated read: id `tl_`+24 hex, lstat chain no
  symlinks, manifest/entry regular and within caps, valid UTF-8, wasm SHA-256 must match the manifest; writes nothing; operator grant uses it
  instead of a server `@fs` reader) and `sync_active_tools(home, specs)` (full idempotent sync: validate names and reject duplicate name/id up front — tool-id format is checked when its candidate is read;
  remove every entry not in the desired set first, including revoked/stale/orphan files and hidden `.tmp-*`/`.old-*`, unlinking symlinks without
  following; materialize desired tools from candidates via the existing atomic `0755`/`0644` replacement, **requiring the candidate manifest
  `name` to equal the desired active name** (mismatch is a per-tool error with last-good preserved, others proceed); join per-tool failures as
  `could not materialize active tool "name": ...`; preserve an existing last-good active dir for a failed tool; refuse symlinked/non-directory
  roots; empty specs create no `tools/`/`active` dirs; no DB/toolhost/policy/candidate deletion). Server `mcp_registry.mbt` adds
  `load_active_tool_specs`/`sync_tool_active_dirs`/`refresh_tool_active_dirs` and the package-level process-local `@async.Mutex`
  `tool_active_lock`; `tool_control.mbt` reads candidates through durable for grant, pre-materializes before the DB activation
  (candidate/materialize failure → 500, DB pending unchanged; **DB failure rolls back via a DB-derived active-dir refresh — pending orphan
  removed, other active tools preserved, no blind remove-by-name — and returns 500**), runs the sync after committed
  activation/auto-activation (warn/failed fact, never a post-commit 500), and revokes **DB-first**
  (`repo.revoke_tool` commits, then the sync; DB failure leaves the active dir untouched and returns 500; committed revoke with sync failure
  returns 200, keeps the revoked fact, still removes the tool from the catalog when its refresh succeeds, leaves a failed `sync_tool_active` row retried at startup or
  reconcile; the old pre-DB `remove_active_tool` is gone). Grant, auto activation and revoke run in locked critical sections that acquire
  `tool_active_lock` **before** the pending/live status check and hold it across candidate read/pre-materialize, DB commit and sync + marks
  (a concurrent second grant sees the committed state — one 200, one 409; a stale snapshot cannot re-materialize a revoked tool or mark newer
  rows done). `outbox.mbt` adds the `sync_tool_active` handler (load DB active tools → durable sync → mark only that group's ids, under
  `tool_active_lock`; load/sync failure is a `200` failed fact; only outbox-table read/mark/summary errors are `500`; both actions at
  most once per batch; unknown actions failed factually; no DB facts/grants/toolhost/audit/journal changes, no toolhost start/stop). Startup
  runs `refresh_tool_active_dirs` (self-locking) **before** the existing lazy-start/refresh check (repairing DB-active dirs and removing orphans/hidden entries
  first; sync itself never starts/stops a toolhost, but the existing lazy rule may then start the managed toolhost when active dirs remain
  nonempty on the socket backend; external override/Noop unaffected; **a failed startup sync does not block the lazy rule**), then provider reload, catalog refresh and the startup warning; a fresh
  home still records one done `toolhost` row and creates no `tools/`/`tools/active` dirs; warning text now ends `retries host-owned projection
  writes (MCP catalogs, tool active dirs)`. **Compatibility:** an older wave-5 v7 console treats `sync_tool_active` as an unknown action failed
  fact and does not maintain active dirs (no data loss; keep the pre-upgrade backup). **Freehand:** DB active rows decide the desired active
  set; candidates are authority for artifact bytes; active dirs are derived/non-authoritative and now outbox-backed; last-good active dirs are
  preserved on per-tool failure; missing/invalid candidates are failed facts (may name the candidate/active path; no secret/argv); revoke is
  DB-first; the model still cannot write the store and gets no new route/prompt/tool/capability; no auto-enable/grant/capture; person-triggered
  reconcile or next explicit boundary only; no background loop. **Residuals:** a persistently failing revoked active-dir removal can leave a
  stale dir that a hot-reloading toolhost may still serve until a boundary/reconcile succeeds (catalog no longer advertises it; failed fact
  visible; person can retry); last-good bytes can still be served while a candidate read fails; `lstat` non-not-found errors are treated as
  `Unknown`/absent (EACCES/EIO edge; a sync could mark done with inaccessible remnants); a failed startup sync does not block the lazy rule;
  candidate read is lstat-then-read (TOCTOU); the toolhost scans hidden/symlinked entries (pre-existing); the lock is process-local only (one
  console process per home; no cross-process lock); the pre-existing toolhost start/stop-before-row gap remains. No schema/API/route/audit/WIT/interface/package
  change; wave-6 package tests are **db 58, repo 3, durable 42, server 104** with console **560** and native **622**. The **agent bash
  basics closure** (2026-12-28, including its P0/P1 containment, residual-closure, nested-bwrap, Freehand-alignment, timeout-fact,
  home==workdir private-state-hiding and agent-kernel edge follow-ups)
  then adds 1 kernel prompt test, 1 Rust host unit test, 31 `tests/host_tests.sh` assertions (234 `ok` lines; the previous 29 plus the
  two timeout-fact checks — `timed_out: true` in journal and task ledger on a timeout, absent on an explicit cancel; the host timeout
  test observes the deadline through `task all` alone — alongside the
  `task all` paths for a finished agent task, running and cancelled tasks, an all-background batch's two tasks/logs and `task all`
  entries, and a no-blank-line timed-out task log), 15 `tests/local_sandbox_tests.sh` bwrap assertions (63 `ok` lines with bwrap;
  the previous 9 plus six same-home assertions for `LIMES_HOME == workdir`), and 2 `tests/llm_tests.sh` checks (21→23; the
  second-overflow scenario: `a second context overflow fails the run with the typed error` (`1|yes`) and `a second overflow keeps
  memory and makes no third request` (`yes|yes|no|7`); the protocol unknown-action test expects `exec, task or done` with `job`/
  `subagent` still accepted legacy aliases; the protocol and prompt tests were updated with the factual
  wording/error strings
  and no-workflow-advice checks, the timeout-fact assertions extend the existing host tests, the Rust timeout test asserts the exact
  output, and the bwrap unit test was extended, so
  MoonBit 850 and Rust 266 are unchanged), so current totals are **850** MoonBit (wasm 117 / js 111 / native 622; console 560
  unchanged), **266** Rust and **1979** shell checks; Node 151 unchanged; production files 94; layer gate 7 `ok`/94/8; security gate 6
  ok/94.
- **Still debt (Phase 4 remainder and beyond):** two projections are outbox-backed — MCP catalogs and tool active dirs; other cross-store writes (file seeds/uploads/
  workspaces/snapshot blobs, human files, Git seeds, skills bytes/enable state) still use
  explicit-boundary materialization plus rollback-on-known-error without outbox rows; the pre-existing toolhost start/stop-before-row gap
  remains, and a persistently failing revoke active-dir removal is a stale-dir residual risk (repaired when a boundary/reconcile succeeds; if it keeps failing, startup sync also fails and the lazy rule may still see the stale dir). There is no outbox pruning/retention, no UI panel for outbox/reconciler (API, startup explicit boundary + warning
  only), and no background/automatic reconciler (startup/explicit boundaries may materialize idempotent catalogs and sync active dirs). **Phase 2 is not complete:**
  the remaining main file/blob store (`files.mbt` incl. `artifact_manifest.mbt`, `human_files.mbt`, `git.mbt`, `skills.mbt`) and toolhost
  lifecycle still live in `console/launcher`; tool manifest validation sits in durable rather than core (core policy/validation target
  debt). The Postgres seam (and the target repository/runtime/durable ports for the remaining file/store operations) remains
  Phase 3/ADR 0032. A journal/checkpoint is reported as facts (`verified`/`stale`/`missing`/`invalid`, `unknown` starts) and never
  auto-repaired, auto-resumed or retried. Catalog writes and retention are explicit-boundary durable maintenance, not
  policy/advice/automatic retry; durable is the sole production secret-value reader/writer (writes only from the person-authenticated
  registry API, reads only via core's `SecretReadPort`/discovery) and never logs, stores values in DB or passes them in argv; nothing
  writes the journal/checkpoint.

Ownership matrix, phases and Freehand guardrails: [ADR 0037](adr/0037-durable-and-sqlite-layers.md#freehand-check); compact summary:
[architecture](architecture.md#storage-layers-durable-facts-and-the-sqlite-control-plane).

### Filesystem and replica requirements

- **Local POSIX filesystem only:** WAL needs shared memory and POSIX locking; no NFS/SMB/RWX for `<home>`/`console.db`. **Windows/Kiri:** the
  state root must be on WSL ext4 (default `<WSL home>/.limes`; a Windows-drive/DrvFs state dir is refused). **macOS:** the state root is the
  `limes-console-state` Docker volume on the VM filesystem; do not replace it with a host VirtioFS bind. Export the volume (stop the console first)
  plus `<config>/secrets` and `git.token` to back up. **One console replica** (one
  writer; multi-node/HA is Phase 3 Postgres). **Kubernetes:** the DB lives on the console's own `/state` PVC (`limes-console-state`), single-node in
  Phase 1. **Windows/Kiri:** state root on a WSL ext4/Kiri volume, not DrvFs. **Ownership:** host-owned, outside the agent's write reach; the console is
  the only DB writer; the toolhost reads `<home>/tools/active` and its own state under `<home>/tools/state/idempotency.json`, and writes only that state; session records remain model-writable files; human-file bytes sit on the read-only
  `/human` channel. Detail: [architecture](architecture.md#storage-and-trust-domains-sqlite-wal-plus-files).

### Legacy files: imported once, then `.imported`

On first open a fresh `console.db` imports `launches.jsonl`, `console-audit.jsonl` and `files/<session>/{sources,artifacts}.json` in one `BEGIN
IMMEDIATE` transaction (torn entries skipped). Consumed files are best-effort renamed `<name>.imported` (warning on rename failure); a
`legacy_imported` flag prevents re-import and `.imported` files are inert. New sessions never write the legacy files; existing snapshot directories
are reused. The importer scripts only `outputs`/`pinned` rows (no `declared` rows; imported sources get `NULL` Git columns). A failed import leaves
the DB unmarked for retry. No automatic downgrade: to roll back, stop the console, back up `console.db`, restore the pre-migration files (or remove
the DB and rename `.imported` back), then run the old binary; keep DB and `.imported` together until verified.

### Backup and restore

`console.db` holds launches, idempotency, audit history, file-fact/human-file metadata, (P1b) `projects` and Git source rows, (ADR 0033)
tool/build/grant/control-event rows and (ADR 0035) the person registries (providers, MCP servers, skills metadata, secret metadata, toolhost). Back it
up together with the secret store and the rest of the state:

- **Online:** `sqlite3 <home>/console.db ".backup /path/console.db"` or `sqlite3 <home>/console.db "VACUUM INTO '/path/console.db'"` (safe while
  running).
- **Offline:** stop the console and copy `console.db` **together with** `console.db-wal` and `console.db-shm`; copying only `console.db` while it runs
  can lose committed transactions.
- **Restore:** stopped, put the backup (and its `-wal`/`-shm` if copied) back at `<home>/console.db`; `.imported` files are not needed.
- Also back up snapshot blobs (`files/<session>/artifacts/`), tool artifacts (`tools/candidates/` — authoritative artifact bytes — and the derived
  outbox-backed `tools/active/` projection; both are written only by
  `console/durable/tools.mbt` at explicit validated boundaries, and the toolhost serves the
  materialized files; active dirs regenerate from DB active tools + candidates at the next boundary/startup/reconcile, so a backup
  without `tools/active/` is recoverable) **and `<home>/tools/state/`** (the managed toolhost's idempotency facts; a restored `tools/` without it loses
  idempotency history), imported skills (`skills/`), seeds (including `.git`), the human channel (`files/` and `project.md`) and `sessions/<id>/`
  (the journal/checkpoint/transcript inside `sessions/<id>/` are the facts `GET /api/sessions/{id}/journal` reads; a restored session missing them
  reads as `available:false`/warnings, never invented).
  **The console secret store (`<config>/secrets`; values written/deleted only by `console/durable/secrets.mbt`) is separate from `console.db` and must be protected and backed up with it**: the DB holds only
  `credential_ref` ids, so a DB restore without the secret store leaves providers/MCP servers without credentials (they fail leases clearly; they are
  not silently recreated; the APIs/UI report the missing file and leases/discovery refuse it). Per-session catalogs regenerate. The schema-v7
  `outbox` rows are part of `console.db` and need no separate backup item; restore them with the DB (they are durable-projection facts, never
  task/tool history, and are not pruned yet). On K8s:
  DB/snapshots/`tools/`/`skills/`/catalogs on `limes-console-state`, secret values on `limes-console-secrets`, human
  files/`project.md` on `limes-human-channels`, repo seeds/session records on the shared session-records claim — back all of them up together. Pushed
  branches live in the remote; `git.token` is a separate secret. See [operations](operations.md#console-state-store-sqlite-wal).

### Troubleshooting `console.db`

- `could not open ...` / WAL refused: the state root is not a local POSIX filesystem (NFS/SMB/RWX) or is a Windows DrvFs path. Move `<home>` to a
  local disk / WSL ext4/Kiri volume; do not disable WAL.
- `database is locked`: two writers (usually a second console replica or an external `sqlite3` write). Keep one console replica and use read-only
  queries/`.backup`; `busy_timeout` is 5 s.
- `permission denied` on `console.db` or `-wal`/`-shm`: the console user (root bootstrap `0:0`, non-root host uid:gid, or the image uid) must own the
  state directory and DB files.
- A session's file facts disappeared from the Files view: check it is the same `console.db` (same `LIMES_HOME`) and its `sources`/`artifacts` rows
  exist; a legacy `sources.json` renamed `.imported` is not read again.
- `console.db` lost or corrupted: stop the console and restore a backup; deleting the DB discards
  launch/idempotency/audit/file-fact/human-file/project/Git-source/registry metadata (not snapshots, human bytes, `project.md`, repo seeds, skill
  bytes, tool artifacts or session records). A DB restored without the matching secret store leaves providers/MCP servers lacking credentials; restore
  both. Do not start an old file-based binary against DB-only state expecting old files to be recreated.
- `the console secret directory is empty; set LIMES_CONSOLE_SECRETS_DIR …` / `refusing to use the console secret directory …`: the secrets dir is
  unset, a symlink or not a directory. On the local path `start` sets `/config/secrets`; for `serve` set `LIMES_CONSOLE_SECRETS_DIR` (or let it
  default to `<home>.secrets`); restore the real directory (do not symlink it).
- `the database schema version 8 is newer than this console supports (v7)`: the DB was migrated by a newer console. No automatic downgrade; restore
  the pre-upgrade backup, or let the newer console open the older DB after taking a backup.
- **Git/push/project/human/declared failures:** see [Repository sources](#repository-sources-git-p1b),
  [Export/push](#export-a-patch-and-push-a-branch), [Projects](#projects), [Human files](#human-files-in-a-running-session-humanfiles) and [declared
  artifacts](#outputs-declared-artifacts-and-keep-as-output-pin); common errors are also in the main [Troubleshooting](#troubleshooting) table. Missing
  `git` in the image, a token-file error or a DB/human-channel failure is 500; clone/auth/remote and project validation errors are 400; seed-over-cap is
  413; push conflicts are 409.


## Tools: Wasm tool artifacts

The console serves Wasm tool artifacts built with `limes-forge` and served by `limes-toolhost` through the MCP lease path. The loop is closed ([ADR
0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)); Phase 1 model-proposed tool sedimentation ([ADR
0033](adr/0033-model-proposed-tool-sedimentation.md)) adds the **model-proposed path** beside person-configured MCP servers and manual artifacts. Since
v0.21.0 the MCP server registry, MCP secrets and the active DB tools live in `console.db`/the secret store, and the console manages the local
`limes-toolhost` container from the dedicated image ([ADR 0035](adr/0035-person-console-registries-and-toolhost.md)). Protocol, validation grammar,
API view, Proposals DOM and hot-reload rules: [mcp.md](mcp.md#model-proposed-tools-adr-0033-phase-1); this is the local recipe.

### 1. Build the images and the tool

```sh
just image-code-moonbit   # limes:code-moonbit: MoonBit + limes-forge + limes-toolhost
just image-toolhost       # limes-toolhost:dev: static limes-toolhost + moonrun, no compiler
```

A session builds/tests a tool only in the builder image with `forge` (and `shell`) granted: configure the console's session image with
`setup --image limes:code-moonbit`, or under `serve` set `LIMES_LAUNCHER_IMAGE=limes:code-moonbit`; for a direct run use `LIMES_IMAGE=limes:code-moonbit
LIMES_ALLOW_SHELL=1 LIMES_ALLOW_FORGE=1 limes run ...` with a provider configured in the console (or a legacy gateway env key). The New form sends
`task`/`model` and (with **Run commands**) `allow_shell: true` plus `sources`; `allow_forge` is API-only:

```sh
curl -sS -X POST "http://127.0.0.1:18991/api/sessions" \
  -H "Authorization: Bearer $LIMES_CONSOLE_TOKEN" -H 'Content-Type: application/json' \
  -d '{"task":"build and test the word_count tool","allow_shell":true,"allow_forge":true}'
```

The model writes `tool.json` + `src/main.mbtx` and runs `limes-forge build <dir>` / `limes-forge test <dir>`; the artifact is
`<dir>/dist/tool.manifest.json`. Both grants default to false for a console-launched session; `LIMES_ALLOW_FORGE=0` refuses a direct `limes-forge`
command naming the grant (best-effort; the builder image is the gate). A tool-first session on the builder-image console is still kept to the
`limes-mcp` bridge by the grants.

### 2. Model-proposed tools (Phase 1, ADR 0033)

The model proposes; the console validates/materializes (the store is `console/durable/tools.mbt` since wave 5) and owns `console.db`; `limes-toolhost` remains a DB-free directory server:

```sh
limes-mcp call limes_control tool.propose '{"manifest_path":"dist/tool.manifest.json"}'
```

The console reads only `<home>/ephemeral/<session>/work/<manifest_path>` and copies candidates to `<home>/tools/candidates/<tl_id>/`
(host-owned derived files written only by `console/durable/tools.mbt` at explicit validated boundaries; the model cannot write the store; candidates are
authoritative artifact bytes and the active dirs are the derived outbox-backed `sync_tool_active` projection, synced at activation/revoke/startup/reconcile,
with a stale-dir residual risk if a revoked removal keeps failing). Limits: manifest
≤ 256 KiB, Wasm 1 B–32 MiB, 200 live/64 pending tools, one live name and one row per `(name, version)`; invalid proposals are not stored and append
`tool_propose_denied`. Pure-compute tools auto-activate (**session** scope; `LIMES_TOOL_AUTO_GLOBAL=1` pre-authorises **shared**; the model cannot
widen scope); pending proposals show a count badge on the sidebar **Proposals** button while the view is closed (the session-list poll refreshes it; the list itself is not refetched while the view is open), and opening, in-view **Refresh** and successful actions refresh toolhost state before loading so `served` is current (an open waits for an in-flight refresh). Capability-bearing tools (`fs`/`net`/`env`/`process`) stay `pending` until the person grants the full set in **Proposals** (facts,
grant/reject/revoke, no ranking) or via the API (404/409/400/500). Person actions append `control_events` (six actions, separate from
`console_audit`):

```sh
export CONSOLE=http://127.0.0.1:18991
export TOKEN=...   # LIMES_CONSOLE_TOKEN

curl -sS -H "Authorization: Bearer $TOKEN" "$CONSOLE/api/tool-proposals" | jq .
curl -sS -H "Authorization: Bearer $TOKEN" "$CONSOLE/api/tool-proposals" | jq '
  .tools[] | select(.status=="pending") | {id,name,version,scope,requested_permissions,served}'

# grant capabilities to the proposing session (default) or shared:
curl -sS -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json'   -d '{"scope":"session"}' "$CONSOLE/api/tool-proposals/<tl_id>/grant"
# or reject a pending proposal / revoke an active tool:
curl -sS -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json'   -d '{"reason":"not now"}' "$CONSOLE/api/tool-proposals/<tl_id>/reject"
curl -sS -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json'   -d '{}' "$CONSOLE/api/tool-proposals/<tl_id>/revoke"
```

**Serving.** The console materializes active DB tools under `<home>/tools/active/<name>/`; the managed local `limes-toolhost` container serves them at
`http://limes-toolhost:19876/mcp/<name>` (catalog server `limes_tool_<name>`). The console starts it on demand when a tool is activated, on
`POST /api/toolhost/start`, and at startup only when `<home>/tools/active/` already has a tool; unknown `/mcp/<name>` is 404 and
invalid/duplicate entries are skipped with a warning. `start` forwards
`LIMES_TOOLHOST_URL`, `LIMES_TOOLHOST_IMAGE`, `LIMES_TOOL_AUTO_GLOBAL` and `LIMES_TOOL_PROPOSALS` when set (`LIMES_TOOLHOST_IMAGE` defaults to
`limes-toolhost:dev`); see [Toolhost: managed local container](#3-toolhost-managed-local-container). `limes_control` is offered only when
`LIMES_TOOL_PROPOSALS` is on **and** the console knows its own internal URL (`LIMES_LAUNCHER_MCP_INTERNAL_URL`) and `LIMES_MCP_INTERNAL_TOKEN`; the
gateway adds `x-limes-session-id` only for that lease. With a running managed toolhost (or an external `LIMES_TOOLHOST_URL`), active DB tools appear
in catalogs as `limes_tool_<name>`; when the toolhost is unavailable they stay recorded but `served:false`, in no catalog and not callable. With
proposals disabled, existing DB tools still serve. Per-session catalogs live at `<home>/mcp/catalogs/<session>.json` (`LIMES_MCP_CATALOG` points at
the session's file; `<home>/mcp/catalog.json` is the global default). Person-created MCP servers may not use `limes_control`/`limes_tool_*`; DB
tools ignore the MCP server allowlist. Workflow: build/test → propose → grant/reject/revoke → toolhost running → call via `limes-mcp`.

### 3. Toolhost: managed local container

Locally the console's socket launcher owns one container named `limes-toolhost` on `limes-console-net` from `LIMES_TOOLHOST_IMAGE` (default
`limes-toolhost:dev`; the released image is `ghcr.io/xudaotutou/limes-toolhost` with the same tags as the runtime/console images):

- mounts `<host_home>/tools/active` read-only at `/tools` and `<host_home>/tools/state` read-write at `/state`, runs
  `serve --tools-dir /tools --listen 0.0.0.0:19876` with `LIMES_TOOLHOST_STATE=/state/idempotency.json`, publishes **no host port**, and
  carries ownership labels (`app.kubernetes.io/name=limes`, `limes/console-role=toolhost`, `limes/console-managed-by=limes-console`);
- is started lazily (at console startup only when active tools already exist, on first tool activation, or by `POST /api/toolhost/start`);
  `POST /api/toolhost/stop` and `/restart` act on the owned container, and `limes-console down` removes it best-effort (only when its labels
  match — a foreign same-name container is never touched);
- reports real state at `GET /api/toolhost` and in the **Toolhost** view: `{mode, url, image, status, detail, updated_at}` with `status` one of
  `running`, `stopped`, `starting`, `failed`, `unsupported`, `external`. A missing image is a soft `failed` with a build hint
  (`just image-toolhost`); the console keeps running and active DB tools stay unserved until the image exists and it starts.

`LIMES_TOOLHOST_URL` remains only as an **external override** for tests or a hand-run toolhost: when set, `mode` is `external` and the console never
starts, stops or restarts a container. To run one by hand on the console network (for explicit manifests, or `--tools-dir` without the managed
container):

```sh
just image-toolhost
docker run -d --name limes-toolhost-external --network limes-console-net \
  -v "$LIMES_HOME/tools/active:/tools:ro" limes-toolhost:dev \
  serve --tools-dir /tools --listen 0.0.0.0:19876
# then start the console with an external override; active DB tools use http://limes-toolhost-external:19876
export LIMES_TOOLHOST_URL="http://limes-toolhost-external:19876"
```

Bound to `0.0.0.0:19876` **inside** the private network and never published (`serve` executes artifacts). `LIMES_TOOLHOST_STATE` (or
`LIMES_TOOLHOST_STATE_DIR`, using `<dir>/idempotency.json`) persists idempotency records across restarts. The **managed container sets
`LIMES_TOOLHOST_STATE=/state/idempotency.json` on the `<home>/tools/state` mount**, so started/finished idempotency facts survive container
recreate; it still never auto-retries an unknown outcome, and the state only records those call facts (never a task queue). Back up
`tools/state/` with `tools/`. A hand-run/external toolhost sets its own state env/volume. A host toolhost on `127.0.0.1` is
unreachable from a gateway container; Kubernetes uses a Service/Pod name (its example is unchanged this iteration:
[k8s/README.md](../k8s/README.md#tool-sedimentation-phase-1-adr-0033)).

### 4. Person-managed MCP servers and manual artifacts

The old file-based registry is gone. Add a server in the **MCP** view or with the person API: the console stores `{name, url, auth_header?,
tools?, artifact?, credential?|credential_ref?, sessions?, enabled?}` in `console.db`, and the gateway leases a credential (if any) from the console
secret store. The person supplies the tool list (`[{name, description?, inputSchema?}]`) or stores the server with `tools: []` and clicks **Discover tools** to fetch its live `tools/list` (see the MCP view below); adding/editing the server makes no network probe and nothing discovers in the background. For a hand-run or external MCP server, list its tools explicitly:

```sh
export CONSOLE=http://127.0.0.1:18991
export TOKEN=...   # LIMES_CONSOLE_TOKEN

# a write-only secret (optional for a public server), referenced by id
curl -sS -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"kind":"mcp","label":"tools token","value":"sentinel"}' "$CONSOLE/api/secrets"
# -> {"secret":{"id":"sec_…","kind":"mcp","label":"tools token","fingerprint":"…",…}}   (value never returned)

curl -sS -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"name":"limes_tools","url":"http://limes-toolhost:19876/mcp","auth_header":"authorization",
       "tools":[{"name":"hello_tool","description":"hello","inputSchema":{"type":"object","properties":{}}}],
       "sessions":["session-a"],"credential_ref":"sec_…"}' \
  "$CONSOLE/api/mcp-servers"
```

For a local Wasm artifact on a hand-run toolhost, add the optional `artifact` object (same metadata shape as the manifest: `name`, `version`,
`description`, `runtime:"moonrun-v1"`, `sourceSha256`, `wasmSha256`, `visibility`; also editable as **Artifact JSON** in the MCP form). `visibility` is display metadata only — `sessions` is the
authorization allowlist; a `session` artifact with no allowlist is still available to every session.
`limes-toolhost register --print <manifest...> --url <url>` remains a manifest-verifying helper that prints the server entry for manual transcription;
its `--registry` file is no longer read by the console. `GET /api/tools` remains the read-only artifact view over DB `mcp_servers` rows carrying
`artifact` metadata; DB-proposed tools stay on `/api/tool-proposals`. Full shape and validation: [mcp.md](mcp.md#artifact-metadata-and-get-apitools).

### 5. Hot-add and reuse

**Model-proposed/DB tools** hot-reload through `console.db` + `<home>/tools/active/<name>/` + rewritten catalogs; the managed toolhost scans the
active directory per request. **MCP servers** take effect when the console writes the next catalog (`POST /internal/mcp/policy`/`lease`, session
creation, or the next MCP-touching request) — no restart, no file to edit. A tool-first session reaches tools through the constrained bridge:

```sh
limes-mcp list
limes-mcp describe limes_tools hello_tool
limes-mcp call limes_tools hello_tool '{"text":"x"}'
```

The call appears in the gateway ledger as `mcp:<server>/<tool>`; the result is ordinary untrusted tool output. Arbitrary commands are refused by the
tool-first policy, and a call is one shell + CLI round trip (no typed `tools` import: ADR 0029).

**Limits and safety.** The toolhost reads `<home>/tools/active` and its own `<home>/tools/state/idempotency.json`, writes only that state, never `console.db`, and
holds no DB/compiler/provider/MCP key. The active directory is mounted read-only and the state directory read-write; the toolhost stays on the
private console network and is never published publicly (it executes artifacts). Tool candidates/active are written only by
`console/durable/tools.mbt` at explicit validated boundaries (candidate read/validation for grant, full sync at activation/revoke/startup/reconcile;
manifest/digest/size/symlink validation, `0755`/`0644` modes, atomic replacement); the launcher no longer owns them. Active dirs are the second
outbox-backed projection (`sync_tool_active`, target `tools/active`, schema still v7): DB active rows decide the desired set, candidates are
authority and the candidate manifest `name` must equal the desired active name (mismatch is a per-tool error, last-good preserved), last-good
dirs are preserved on per-tool failure, revoke is DB-first, and grant/auto/revoke/reconcile/startup active-dir work serializes on the
process-local `tool_active_lock` (one console process per home; no cross-process lock) with DB-derived rollback on a failed activation (no
blind remove-by-name). A persistently failing revoked-dir removal is a stale-dir residual risk until a boundary/reconcile succeeds; last-good
bytes can still be served while a candidate read fails; `lstat` non-not-found errors are treated as `Unknown`/absent (EACCES/EIO edge); a
failed startup sync does not block the lazy toolhost rule; candidate read is lstat-then-read (TOCTOU); the toolhost scans hidden/symlinked
entries (pre-existing).
`limes:code-moonbit` is the only builder image. Quotas, size limits and digest validation reject clearly and never truncate. The **Proposals** view
is the UI for DB tools; the **MCP** view configures person MCP servers; no marketplace or OCI publication. Back up `<home>/tools/`, `console.db` and
the secret store together; catalogs are derived. A separated sandbox cannot reach the gateway, so networked MCP there waits for the broker in
[limitations](limitations.md). **Freehand:** the model decides what to keep/propose/call/retry; the environment supplies facts and bounds;
capability authority stays with the person (`LIMES_TOOL_AUTO_GLOBAL` default off); no automatic capture, capability-gap counter, `reusable` flag,
auto-deopt, executor routing or workspace tools; the model cannot write the candidate/active store or edit grants, and no new model
capability/route is added by the durable move — [ADR 0033 §Freehand check](adr/0033-model-proposed-tool-sedimentation.md#freehand-check),
[ADR 0037](adr/0037-durable-and-sqlite-layers.md).

## `serve` and the environment-driven console

`serve` (or no command) is the console without `config.json`: the environment is the configuration (console image entrypoint and Kubernetes mode).

- **Authentication** is one shared bearer token: `serve` requires `LIMES_CONSOLE_TOKEN` at startup; `LIMES_PERSON_LABEL` (default `person`) labels
  the person (`LIMES_CONSOLE_TOKEN_USER` is removed and ignored). Only those two configure auth; no per-user identity, role, alternate auth mode or
  admin-only endpoint — the token holder sees every session and may call retention. `serve` **starts without a provider**: provider/MCP lease requests
  fail clearly until the person configures one in the console; `LIMES_PROVIDER_KEY_FILE` is not required (K8s/legacy only).
- **`LIMES_CONSOLE_LISTEN`** defaults to `127.0.0.1:18991`; the container sets `0.0.0.0:18991`. No TLS: loopback or a private network/TLS proxy; a
  non-loopback listener warns.
- **State and launching:** `LIMES_HOME`, `LIMES_UI_DIST`, `LIMES_LAUNCHER=none|socket|k8s` (`none` default, read-only; legacy
  `local|kiri|docker|podman` aliases remain), `LIMES_LAUNCHER_PROFILE`, `_SOCKET`, `_HOST_HOME`, `_NETWORK`, `_MCP_INTERNAL_URL`,
  `LIMES_MCP_INTERNAL_TOKEN`, `_CMD`, `_IMAGE`, `LIMES_PROVIDER_KEY_FILE` (K8s/legacy only), `LIMES_LAUNCHER_KEY_SECRET` (K8s), `_NAMESPACE`, the
  PVC/API variables, `LIMES_CONSOLE_SECRETS_DIR` (default `<home>.secrets`), `LIMES_PERSON_LABEL`, `LIMES_TOOLHOST_URL`,
  `LIMES_TOOLHOST_IMAGE`/`LIMES_TOOLHOST_CONTAINER`/runtime socket as needed by the managed toolhost, and runtime knobs `LIMES_LAUNCHER_USER`
  (`1000:1000`), `LIMES_LAUNCHER_SELINUX` (`auto|on|off`), `LIMES_LAUNCHER_PULL` (`auto|always|never`). `FileLimits` reads the nine limits;
  `GET /api/host` reports `files` (true for socket or K8s with `LIMES_LAUNCHER_STATE_PVC`; else false) with `host_bridge: null`. **Host bridge env (P2):** `LIMES_HOST_BRIDGE_URL` and `LIMES_HOST_BRIDGE_TOKEN` (both or neither; loopback URL,
  64-hex token) enable the bridge and `/api/host` reports `{"url","token"}`; `start`/`up` set them only when the bridge came up; K8s and hand-run
  `serve` stay `null`; no other route exposes them.
- **Git tokens (P1b and skills)** are separate: `LIMES_GIT_TOKEN` / `LIMES_GIT_TOKEN_FILE` / `LIMES_GIT_USERNAME` (default `x-access-token`) are read
  from the console/launcher env, with config-directory `git.token` (parent of `LIMES_CONSOLE_SECRETS_DIR`, else `LIMES_CONSOLE_CONFIG_DIR`, else a
  legacy `LIMES_PROVIDER_KEY_FILE` sibling) as the local default; `start` mounts `/config` and forwards none of the three.
- **Person label, quotas, retention, audit:** `LIMES_PERSON_LABEL`, `LIMES_MAX_SESSIONS_PER_OWNER`, `LIMES_MAX_SPEND_USD_PER_OWNER`,
  `LIMES_RETENTION_DAYS`, `LIMES_AUDIT_FILE`; `start` forwards the first four plus the nine limits and fixes `LIMES_AUDIT_FILE=/state/audit/usage.jsonl`
  (host value ignored); hand-run `serve` and K8s honour their env's value. Quotas apply to the person label; retention report/prune are token-holder
  actions and prune only `ephemeral/`. API contract: [the console](../console/README.md); K8s: [deploying](deploy.md#the-console-optional).
  `setup`/`start`/`down` are single-host only.

## Legacy: host-CLI launcher and host-run `serve`

The legacy host-CLI launcher (`LIMES_LAUNCHER=local|kiri|docker|podman`) and a host-run `limes-console serve` remain in the code for compatibility
and tests only; they are **not a deployment shape** and are archived from the current guides. See
[archive/legacy-host-cli/README.md](../archive/legacy-host-cli/README.md) for the old behavior, code locations and caveats. `kiri-socket` remains an
alias for `socket`, and existing `config.json` files keep working (`setup` adds `console_image`/`socket`).

## Data, sessions and stopping

Under the state home, each path's writer and role are in the [storage layout](#storage-layout-retention-and-deletion) and
[architecture](architecture.md#storage-and-trust-domains-sqlite-wal-plus-files): the host entry writes `host-bridge.json`; the host/session process
writes `sessions/<id>/` (model-writable record: `meta.json`, `memory/transcript.json`, `human/inbox.jsonl`, `log/tasks/index.jsonl`, `exec.jsonl`,
`host.pid`, `.lock`); `console/db` writes `console.db` (`0600`); the launcher writes `files/`, `skills/`, `uploads/`, `human/`,
`workspaces/`, `ephemeral/`; `console/durable` writes `tools/` candidates/active (wave 5), the secret store `<config>/secrets` (wave 5;
sole value owner), retention sweeps of `ephemeral/` and derived `mcp/` catalogs; the gateway writes `audit/usage.jsonl`; the console
manages the `limes-toolhost` container; `<config>/git.token` is person-owned; `launches.jsonl`/`console-audit.jsonl` are legacy import inputs
renamed `.imported`; upload staging is TTL-swept and not a source until create.

A console-started session is an ordinary session directory plus a launch record. The browser/API can **start** (`POST /api/sessions`; 501 when
`LIMES_LAUNCHER=none`); **soft-stop** a socket session (`POST /api/sessions/{id}/stop`; 409 when not running/live; 501 for K8s; legacy local uses
`host.pid` + `SIGUSR1`); **delete/stop** (`DELETE /api/sessions/{id}` removes the containers/Pods after checking labels/ownership and keeps the
session record; a local gateway can outlive its agent until then); **message** through the read-only human channel (for a finished socket session a
message replaces the exited containers and continues with the host's explicit `--resume`: the new message is the task and the host prepends its factual recovery briefing from the journal/checkpoint — started-without-finished operations stay **unknown**, and a legacy session with no journal proceeds with the new task while stating that no journal exists; it keeps the model, grants, spend ceiling and `project_id`; continuation is person-triggered only, with no auto-resume/auto-retry/replay); **attach human files** (running only; no message/sources change); **prune** only
`ephemeral/` (`GET /api/retention` candidates; `POST /api/retention/prune`; token holder; rows/snapshots are not pruned; staging is TTL-swept);
**attach files** / **keep deliverables** ([Files and outputs](#files-and-outputs)); and **create from a repo/project, manage Projects, export a patch
and push a branch** ([Repository sources](#repository-sources-git-p1b), [Projects](#projects), [Export/push](#export-a-patch-and-push-a-branch)).

`limes watch` / `say` / `stop` remain the terminal door and need no console. Session files have two readers — Rust `limes-session` (CLI, `limes
watch`) and MoonBit `console/session` — pinned by shared fixtures and the golden harness; see [limitations](limitations.md).

## Security notes

- **Credential boundary (ADR 0035).** Providers and MCP credentials live in the console secret store (`LIMES_CONSOLE_SECRETS_DIR`; local
  `/config/secrets`, `0600` files in a `0700` dir), mounted read-write only into the console container and outside `$LIMES_HOME`; `config.json`,
  `console.db`, audit, catalogs, logs and argv never contain a secret value. The value files are owned solely by `console/durable/secrets.mbt`
  (wave 5: read/health + write/delete; writes only from the person-authenticated registry API; reads only through core's `SecretReadPort` for the
  internal lease endpoints and person-triggered MCP discovery; no secret value appears in errors, and the stable missing/invalid-id/
  symlink/non-regular/no-dir errors omit the secret-file path — some underlying `x/fs` errors may include the operation path and
  secret-directory setup errors quote `<secrets_dir>`). The console reads a value only to answer the internal lease endpoints and
  hands the session's gateway one in-memory copy; the gateway injects it upstream and the agent's argv/env never contain it. `serve` and `start` need
  no `provider.key`; the legacy gateway `LIMES_API_KEY`/`LIMES_GATEWAY_KEY_FILE` path remains only for console-less Compose/manual gateway
  deployments; on K8s the console can lease providers instead of using `LIMES_LAUNCHER_KEY_SECRET` (lease-only config is accepted; a configured key source under lease is ignored with a startup warning), and registry credentials live in the `limes-console-secrets` PVC. The console never prints a secret value or lease; the audit mount gives the gateway only the ledger directory at `/audit`
  and `LIMES_AUDIT_FILE` (fixed under `/state` by `start`); the agent gets neither. Inside `LIMES_HOME` only `<home>/audit` and its subdirectories may
  be mounted; the agent never mounts the config dir or secret store.
- **The console container is root-equivalent** (it mounts the runtime socket) and the console token is a root-equivalent bearer credential in the
  container environment; there is no TLS in the process, so keep the port on loopback and put a TLS proxy in front of a shared deployment. **Kiri is
  root-equivalent** too (`--user <LIMES_LAUNCHER_USER>`, default `1000:1000`, `0:0` root); treat its agents as downweighted. The token is printed once
  and never persisted; no per-user accounts/roles; restarting `start` rotates it.
- **MCP secrets and tokens** live only in the console secret store and are write-only through the API/UI (`GET /api/secrets` returns metadata and a
  fingerprint; `POST` returns metadata only); MCP leases are the only place a value leaves the console. The toolhost stays on the private
  network and carries no key/DB. **Git token (P1b and skill import)** is console-side: resolved from `LIMES_GIT_TOKEN`, `LIMES_GIT_TOKEN_FILE`, or
  config-dir `git.token`, passed only into the `git` child env (never argv/logs/DB/sources/launch records/gateway/agent; errors redact it); URLs must
  not carry credentials; no SSH keys; `git` is a console control-plane dependency; push is a person action (no model/force push, no PR). **Project
  instructions** are person-authored at `/human/project.md`, not prompt injection or host policy.
- **Skills are read-only to the agent.** Imported bytes under `<home>/skills/` are host-owned; local/socket sessions mount them read-only at `/skills`;
  the host indexes them per run and points the prompt only at the index. There is no model write path and no prompt injection; delete/import are
  person actions in the console (audited `skill_import`/`skill_update`/`skill_delete`).
- **Source gates:** `scripts/check-console-security.sh` (in `just check`) enforces key-naming, process-spawn, write allow-list and MoonBack
  confinement rules; it scans both `@fs.` and `@afs.` writes and allows durable writes only in
  `console/durable/{retention,mcp_catalog,secrets,tools}.mbt` beyond launcher/session/src/db (the durable secret store is the only
  production value reader/writer), while `scripts/check-console-layers.sh` holds the SQLite/core/`@fs`/`@db` rules (7 `ok` lines, 94
  production files / 8 manifests); tests/harness/CI smoke cover auth-before-404, constant-time token comparison, allow-listed writes and no-key-in-agent. **Agent
  downweighting is part of the deployment, not a console switch** — quotas and audit are guardrails, not isolation ([limitations](limitations.md), [ADR
  0005](adr/0005-security-posture.md)).

## Runtime profiles and notes

The socket launcher profiles are selected by `LIMES_LAUNCHER_PROFILE=kiri|docker|podman` (from `config.json`'s `runtime` on the local bootstrap). The
legacy host-CLI profiles use the same names.

| runtime | probe | profile notes |
|---|---|---|
| **Kiri** (socket default / primary) | `kiri version`; `kiri info`, falling back to `kiri engine status`; `kiri image inspect` | `kiri run -d --user <LIMES_LAUNCHER_USER> …`, `--cap-drop=ALL`, `--security-opt no-new-privileges:true`, `--pids-limit=256`, `--memory=1g`, `--cpus=1`, `--read-only`, `/tmp` tmpfs; no `--userns=keep-id`. A non-root console container additionally gets the socket's numeric group and group `0` (`--group-add <socket-gid> --group-add 0`) because Kiri's bind-mounted socket appears `root:root` `0660`; a root bootstrap gets neither. Root-equivalent runtime; validated against Kiri 0.3.3 on AlmaLinux 9 (`--user 1000:1000` and `0:0`). On Linux it needs an explicit socket; Windows/Kiri uses `limes-launcher`. |
| **Docker** (fallback) | `docker version`, `docker info`, `docker image inspect` | Agent as `LIMES_LAUNCHER_USER` (default `1000:1000`; host directories must be usable by that uid or mapped); no `--userns=keep-id`. A non-root console container gets the runtime socket's numeric group (`--group-add <socket-gid>`); a root bootstrap gets none. |
| **Podman** (supported) | `podman version`, `podman info`, `podman image inspect` | Rootless Podman (non-root bootstrap) uses `--userns=keep-id` on the console container and `UsernsMode: keep-id` on both the session agent and gateway, mapping the invoking host user; it adds no `--group-add`. Rootful Podman (root bootstrap) omits keep-id everywhere (rootful Podman rejects it): the console runs as `0:0`, the agent keeps `User: LIMES_LAUNCHER_USER`, and the root chown rules apply. Running the bootstrap non-root against a rootful daemon is not auto-detected — keep-id is only for rootless Podman — so use the root bootstrap or explicit user/socket setup. SELinux `:z` on Linux (`LIMES_LAUNCHER_SELINUX`; `auto` = `:z` for Podman on Linux, for Docker/Kiri only when the host reports SELinux) and `LIMES_LAUNCHER_PULL` tune labelling and image policy. |
| **Kubernetes** (advanced) | env-driven only | `deploy/console.yaml` runs `limes-console:dev` with `LIMES_LAUNCHER=k8s` and creates a Pod per session with `kubectl`. Not configured by `setup`/`start`. Soft stop is 501; delete the Pod instead. |

All profiles mount the workspace read-only as a seed, the session state directory writable under `/state/sessions/<id>`, the per-session human
directory read-only at `/human`, and the gateway in the agent's network namespace (`--network=container:<agent>`); socket launches mount the audit
directory read-write at `/audit` in the **gateway only**. Images must be present locally, or `setup` can pull them; `LIMES_LAUNCHER_PULL` sets launch
policy. Full mount/write detail: [architecture](architecture.md#where-things-run-the-console-container-and-the-launcher-seam).

## Testing the console

```sh
just moon-check             # type-check the six-module MoonBit workspace
just moon-test              # kernel, gateway, UI and console package tests
just console-test           # tests for all eight console packages (incl. console/repo and console/durable)
just moon-console-smoke     # loopback smoke: fail-closed, port 0, auth-before-404, static, body limit, SIGTERM
just moon-console-golden    # 43-case black-box contract against committed golden transcripts
just bridge-test            # P2: built Linux bridge binary E2E with a scripted picker (part of just check)
just ui-test                # jsdom wire test, including Open a folder / Save to folder
```

`console/tests/` drives the real binary over loopback with fake runtimes; `moon-console-golden` (CI/release, not `just check`) compares the 43-entry
golden store (43 candidate-recorded transcripts as of ADR 0035; the 18 originally oracle-captured and 25 candidate-recorded cases were re-recorded); provenance, oracle modes and full coverage/counts are in
[verification](verification.md) and the [harness README](../console/tests/README.md). `just console-container-test` (Docker/CI-only) runs `setup` +
`start --detach`, checks labels/network/env/mounts, `/api/health`, `/api/tools`, the P2 bridge lifecycle, a session create/delete, the ADR 0031 files
phase and soft stop (`REQUIRE=1` in CI).

## Troubleshooting

| symptom | what it means / what to do |
|---|---|
| `the config directory … is the same directory` / `is inside the console home` / `the console home … is inside the config directory` | Config dir (secrets, `git.token`) must live outside `LIMES_HOME`, and the home must not sit under the config dir. Move one or set `--config-dir`. |
| `the console state home "…" is unsafe for limes-console start` | Linux `start` refuses `$HOME` itself, `/`, `/root` and `/tmp` as `LIMES_HOME` (the state home is mounted read-write and holds sessions and the control-plane store). Unset `LIMES_HOME` for the default `~/.limes`, or point it at a dedicated directory. |
| `refusing to reuse existing network "limes-console-net"` | A same-named network exists without the label `limes/console-network=limes-launcher` (or with another value), or its labels could not be read; `start` never adopts it. Remove/rename it (`docker network rm limes-console-net` with the containers gone) or fix the label, then rerun. Nothing is changed before the refusal. |
| `no config.json at …` | `start`/`down` need a config written by `setup` in the same config dir (`--config-dir`/`LIMES_CONSOLE_CONFIG_DIR`). |
| `no provider configured` / provider lease fails | The console has no enabled provider yet: add one in the **Providers** view or `POST /api/providers` (a `provider.key` is no longer read by `setup`/`start`/`serve`). On K8s the key Secret reference is optional: lease-only installs need no `limes-credentials`, and a configured key source is ignored with a warning under lease. |
| Toolhost shows `failed` / active DB tools are `served:false` | The managed image is missing (`just image-toolhost`, or set `LIMES_TOOLHOST_IMAGE` to a published tag like `ghcr.io/xudaotutou/limes-toolhost:0.21.2`) or the runtime refused to start it; the view's `detail` says why. Start/restart from the **Toolhost** view or `POST /api/toolhost/start`. |
| `could not run "kiri"` / `probe timed out after 10000ms` / `engine is not ready` | Runtime not on `PATH` or its engine/VM not running. Start it or pass `--runtime`; a probe is bounded at 10 s. |
| `Kiri on Linux needs a Docker-compatible socket …` | Kiri has no fixed socket path: pass `--socket PATH`/`LIMES_CONSOLE_SOCKET` or choose docker/podman; Windows/Kiri uses `tools/limes-launcher`. |
| `runtime socket "…" does not exist` | Daemon not running or `config.json`'s `socket` stale: start it, or rerun `setup --socket PATH`/set `LIMES_CONSOLE_SOCKET`. |
| `image "limes:dev" is not present` / console image missing | Build with `just image`/`just console-image`, or rerun `setup` without `--no-pull`; `start` never pulls. |
| `no built UI found` / `is not a directory containing index.html` | Explicit `--ui-dist`/`LIMES_UI_DIST` invalid: omit it (image `/ui`) or run `just ui` and point at `build/ui`. |
| `could not listen on …` | Address in use/invalid: rerun `setup --listen 127.0.0.1:18991`; for `serve`, set `LIMES_CONSOLE_LISTEN`. |
| `start` fails after starting (`health check failed …`) | Container unhealthy; bootstrap prints the log tail (token redacted) and removes it. Check `config.json`, the secret dir permissions, or an image too old for `LIMES_LAUNCHER=socket` (`just console-image`). |
| A same-named `limes-console` container is foreign / refused | It lacks the three ownership labels (`app.kubernetes.io/name=limes`, `limes/console-role=console`, `limes/console-managed-by=limes-console`); remove/rename it. `start`/`down` never touch foreign containers. |
| `limes-console down` says it removed nothing | No owned container exists (success); session containers and state are left alone. |
| The browser did not open | Use the printed base URL and token; openers are best-effort (`--no-open`/`LIMES_NO_BROWSER=1` disable them). |
| The token was lost, or a page says 401 | `start` prints a fresh token each run and never persists the old one; restart `start`. `serve` uses `LIMES_CONSOLE_TOKEN`. |
| `LIMES_CONSOLE_TOKEN is not set` | You ran `serve` (or no command) without a token; use `start` or set `LIMES_CONSOLE_TOKEN`. |
| `permission denied` writing `sessions/` or `/human` | Container user and home files disagree: sessions run as `LIMES_LAUNCHER_USER` (default `1000:1000`); rootless Podman adds keep-id to the agent and gateway, rootful Podman, Docker and Kiri omit it. A root bootstrap (including rootful Podman) chowns session/ephemeral/audit dirs (failed chown fails the start); a non-root bootstrap runs as host uid:gid with no chown, so its uid must own the dirs. For rootful Podman run the bootstrap as root (or set up the socket/user explicitly); for Kiri the non-root console also gets group `0` so it can open the socket. Adjust `LIMES_LAUNCHER_USER` or run as the matching user. |
| A Kiri launch behaves like root unexpectedly | `LIMES_LAUNCHER_USER` defaults to `1000:1000`; `0:0` deliberately runs the agent as root. Kiri is root-equivalent: downweight its agents and expose no host secrets. |
| `could not give … to …: chown exited …` | A root bootstrap could not hand host dirs to container users: use a numeric `LIMES_LAUNCHER_USER` (`1000:1000` or `0:0`) or run as that user; the start stops before any container runs. |
| `limes-toolhost` container is foreign / refused | It lacks the console's toolhost labels (`app.kubernetes.io/name=limes`, `limes/console-role=toolhost`, `limes/console-managed-by=limes-console`); the console never reads, stops or replaces it. Remove/rename it or use a separate external toolhost via `LIMES_TOOLHOST_URL`. |
| `LIMES_AUDIT_FILE` errors (`is empty`, `must name a ledger file`, `would mount the filesystem root`, `is or contains LIMES_HOME`, `is inside LIMES_HOME … but is not under`) | From `serve`/legacy/K8s that configured `LIMES_AUDIT_FILE`; `start` ignores a host value and fixes `/state/audit/usage.jsonl`. Use a file under `<home>/audit/` (default `<home>/audit/usage.jsonl`; subdirectories allowed) or outside `LIMES_HOME`; not a directory, trailing slash, `/`, the home or an ancestor, or another in-home dir (`sessions`, `ephemeral`, `human`, `workspaces`, `audit2`). Relative paths resolve against the console's cwd. |
| A `POST /api/sessions` is refused with a workspace error | The socket launcher accepts only workspaces inside the state root (`<home>/workspaces/<session>`). |
| `POST /api/sessions` with `sources` returns 400 about `allow_shell` | Sources need shell commands: pass `allow_shell: true` (tick **Run commands**; attaching never ticks it) or remove the files; tool-first sessions cannot read sources. |
| `POST /api/sessions` with a `git` source or `project_id` is refused | One source mode per session (400 if mixed); a git/project create needs `allow_shell: true` and the files capability; failures are 400 (URL/ref/clone/auth), 409 (seed conflict), 413 (seed over cap) or 500 (missing `git`, token-file config, DB/`project.md` failure). See [Repository sources](#repository-sources-git-p1b). |
| "file sources are not available on this console" (400) / `GET /api/host` shows `files: false` | No shared session storage: on K8s set `LIMES_LAUNCHER_STATE_PVC` to the claim and mount it at `/state/workspaces` and `/state/ephemeral` in the console (single-node Kustomize does both); default `deploy/console.yaml` emptyDir reports off. Legacy local launcher reports off and refuses 400; `LIMES_LAUNCHER=none` answers create with **501** (uploads still 400). DB/snapshots stay on the console's own PVC. |
| `POST /api/sessions` returns 409 for duplicate source names, or upload returns 413/415 | Duplicate names conflict (rename and retry; the UI keeps the form and shows the 409); 413 = over `LIMES_MAX_UPLOAD_BYTES`/`LIMES_MAX_SESSION_SOURCE_BYTES` or preview over `LIMES_MAX_PREVIEW_BYTES`; 415 = preview type not text/raster — download instead. |
| A source or output is "missing" after retention | Retention prunes only `ephemeral/`; seeds, `sources`/`artifacts` rows and snapshots persist. `outputs/` snapshot when the artifacts list is read after stop; pin (**Keep as output**) or list before `DELETE`/retention. |
| Human-file attach fails (409/413/400/501) | **Attach file** needs a running session, a complete unexpired staged upload, an unused name, room under shared source limits and `files: true` (400 when off); on K8s also the human claim (`LIMES_LAUNCHER_HUMAN_PVC`; 501 if `human_claim` missing/mismatched). No message, no delete/overwrite. |
| The agent cannot read `/human/files/<name>` (`permission denied`) | Dirs are `0755`, files `0644` (`inbox.jsonl` too); a **pre-existing** dir keeps its mode, so make `<home>/human/<session>` (and `files/`) traversable. `/human` is read-only; human files are not secret. |
| A declared artifact from `outputs/artifacts.json` is missing | Session may still run (snapshot at stop), manifest malformed/oversized (ignored, 256 KiB cap), entry invalid/duplicate/over-limit, path missing/non-regular/symlink/outside, or the manifest itself (never an artifact). Check Outputs after stop; `outputs/` and pin still work. |
| The toolhost is not reachable (`limes-mcp list` empty or fails) | Run `limes-toolhost:dev` on `limes-console-net` bound to `0.0.0.0:19876` and register `http://limes-toolhost:19876/mcp`; registry/secrets mounted into the console and outside `LIMES_HOME`. A `127.0.0.1` toolhost is invisible to a gateway container. |
| `POST /api/sessions/{id}/stop` returns 501 or 409 | 501 = Kubernetes (use DELETE); 409 = agent container not running/session not live on a socket session (use DELETE). |
| Host bridge (P2) symptoms (`no native folder picker available on this host` 503, `host_bridge: null`, save/snapshot 409s, bridge startup warnings, `LIMES_HOST_BRIDGE_*` errors) | See [Operations: Local host bridge troubleshooting](operations.md#local-host-bridge) for picker, state-file, `file changed since snapshot`/`file exists`/`a folder picker is already open`/`a directory` 409s and env cases. |
| WAL/`console.db`/`.imported`/Git/push/project/human-file/declared failures | See [Troubleshooting `console.db`](#troubleshooting-consoledb), [Repository sources](#repository-sources-git-p1b), [Export/push](#export-a-patch-and-push-a-branch) and the file subsections. |

`limes-console --help`, `help setup`, `help start`, `help down` and `help bridge` print the same contract the parser enforces.

## What this page does not cover

- **Installers, signed binaries, Windows native, live real-runtime runs, real provider HTTPS, Kubernetes through setup/start, P3 connectors and the
  bridge as live sync** are not covered or proven here: the console ships as a container image built from source; the Windows/Kiri and macOS host entries
  (WSL/Kiri, Docker Desktop/OrbStack/Colima, PowerShell/osascript pickers, volume state) are implemented and offline-tested but not exercised on those
  platforms; recorded evidence is the containerized Alma9/Kiri run, the earlier host-native AlmaLinux 9.9 / Kiri 0.3.3 flow and the Windows/Kiri E2E;
  a recorded live Docker/Podman/Kubernetes run is pending. See [limitations](limitations.md), [deploying](deploy.md#the-console-optional),
  [archive/k3s](../archive/k3s/README.md) for the parked Kiri/K3s channel, [What is not in P0–P2](#what-is-not-in-p0p1ap1bp2) and
  [Local host bridge limits](limitations.md#local-host-bridge-p2).
- **Person label, quotas, retention and audit details** are in [the console](../console/README.md) and [operations](operations.md).

## Related

- [The console](../console/README.md) — API, launchers, hard contract, MoonBack notes.
- [Console on Windows and Kiri](kiri-local.md) — the same containerized shape through `tools/limes-launcher`;
  [Deploying](deploy.md#the-console-optional) — Compose, Kubernetes, the console image; [Operations](operations.md) — runtime, terminal door,
  environment.
- [Honest limitations](limitations.md) — what is not proven yet; [ADR 0010](adr/0010-moonbit-console.md) and [ADR
  0030](adr/0030-containerized-console-and-socket-launcher.md) — console decisions.
- [ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md) — file I/O; [ADR 0034](adr/0034-local-host-bridge.md) — P2 bridge protocol,
  picker, limits and flows.
