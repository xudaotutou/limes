# Limes

A cloud-native, minimal agent runtime: **Freehand's philosophy** — the model decides the task,
the environment supplies facts and bounds — with one loop in a MoonBit WebAssembly component, a
harness the model picks per subtask, and a boundary stack that starts before the container.

The optional control plane is a single-person MoonBit console on MoonBack 0.9.0 that **always
runs in a container**. `limes-console setup` / `start` is the Linux host entry; Windows/Kiri and
macOS (Docker Desktop, OrbStack, Colima) use `tools/limes-launcher` for the same container.
Sessions start through the Docker-compatible **socket launcher** or a Kubernetes Deployment.
[ADR 0030](docs/adr/0030-containerized-console-and-socket-launcher.md).

| | |
|---|---|
| version | `0.21.2`: **MCP `Discover tools`**, on **person, not operator (ADR 0035)**. v0.21.0 gave the person the console-managed registries in `console.db` schema v5 (providers, MCP servers, skills, secret metadata and the toolhost singleton), a console-owned secret store outside the DB (values only in files, DB refs only), write-only secrets, Git-imported skills mounted read-only at `/skills`, and a local `limes-toolhost` container managed by the console from the dedicated `ghcr.io/xudaotutou/limes-toolhost` image under one principal (`LIMES_PERSON_LABEL`, default `person`; no operator role). v0.21.1 closed the person-flow gaps (Secrets/Retention/artifact UI, **pre-launch provider choice**, disabled-provider overrides, managed-toolhost `served`, duplicate artifacts, secret store outside home, stale-toolhost replacement and audit/import fixes). v0.21.2 adds explicit, person-triggered **MCP discovery** (`POST /api/mcp-servers/{name}/discover` and the **Discover tools** button: `initialize` → `notifications/initialized` → `tools/list`, JSON/SSE, paginated, saved to the server row; bounded and audited; no automatic/background discovery). K8s toolhost lifecycle and skill delivery remain out of scope. **Post-release on main** (after the v0.21.2 tag): schema **v6** audit target detail and `GET,HEAD /api/audit` (ADR 0036) including failure-path/default/override details, K8s `limes-console-secrets` PVC + lease-only provider wiring + secret-store permission init container, pending **Proposals** sidebar badge + toolhost refresh on open/Refresh/actions, credential-file health (`credential_health`/`available`/`problem`) from one shared read validation, MCP discovery using that validation, and **Skills lifecycle**: enable/disable (`.disabled-<name>`), re-import prefill/update, rollback-safe multi-skill import and staged atomic delete. A core-loop closure pass then fixed: console continuation now keeps the session's grants, spend ceiling and `project_id`; `workspace.diff`/patch export contain real deletion hunks with standard `diff --git` headers (so **Save to folder…** sees changed workspace files); K8s pre-creates `workspaces/<session>` for plain state-PVC sessions; the Kiri deploy script pins the secret-perms init container to the local tag; deleting a skill being edited clears update mode; a skill named `import` is reachable by PUT/DELETE. `limes watch` also now reconciles the rebuilt timeline by row content instead of a shifting `seq`, so live tails no longer drop the final turn/status rows. **Local-first platform closure:** Windows/Kiri `up` now forwards the full console env set (quotas, retention, nine file limits, toolhost URL/auto/proposals, `LIMES_LAUNCHER_USER`), probes both images, defaults state to `<WSL home>/.limes`, refuses DrvFs state/unsafe roots, `chmod 700`s WSL secrets, stops the bridge before Docker even when Kiri is down and requires a distro for WSL bridge state; Linux `start` branches rootless vs rootful Podman (keep-id only rootless, gateway mapped too), gives non-root Kiri group `0`, labels/refuses foreign networks, escalates stubborn bridges to SIGKILL and refuses unsafe state homes; **macOS** gains a Node host entry on Docker Desktop/OrbStack/Colima with a Unix-socket transport, host-socket vs VM daemon-socket split, named state volume for SQLite WAL, root console + `LIMES_LAUNCHER_USER` sessions, host config/secrets, `osascript` picker/browser open and env parity. A live Alma9/Kiri 0.3.3 run then verified the containerized Linux console (`setup`/`start`/bridge/session/down, provider lease, mock provider call, ledger) — see [verification](docs/verification.md#real-runtime-evidence-not-part-of-just-check); live Windows/WSL, macOS, Docker/Podman and Apple-Silicon runs remain unverified. **Storage layers** ([ADR 0037](docs/adr/0037-durable-and-sqlite-layers.md), 2026-12-27): console continuation uses the host's explicit `--resume` factual briefing + new task (person-triggered only; a legacy no-journal session proceeds with the new task and states that no journal exists); the managed toolhost mounts `<home>/tools/state` at `/state` with `LIMES_TOOLHOST_STATE=/state/idempotency.json` (idempotency survives recreate; still no auto-retry); `console/core` no longer imports `console/db` (domain records + audit/catalog/secret-read ports) and production core is **filesystem-free**; the new **`console/durable`** read model serves read-only journal/checkpoint facts at **`GET /api/sessions/{id}/journal`** (GET only, no writes/audit/advice, no model route) and now owns the retention sweep, derived MCP catalog writes (behind core's port), usage-ledger read and secret read/health behind core ports; the new **`console/repo`** repository layer drives server/launcher direct `@db` to **0/0** (was 131/28), and `scripts/check-console-layers.sh` gates SQLite/`@db`, the 0/0 ceilings and core's no-`@fs` rule (7 `ok`, 95 production files / 8 manifests at wave 4; **94** at wave 5). **Phase 4 first vertical slice (wave 4, 2026-12-27):** `console.db` moves to **schema v7** with a transactional `outbox`; six MCP/tool/toolhost facts enqueue a `refresh_mcp_catalogs` row in the same transaction; `console/server` adds `GET,HEAD /api/outbox` (facts: pending/failed/done, attempts, bounded `last_error`) and the person-triggered `POST /api/outbox/reconcile` (bounded, idempotent, host-owned MCP catalog writes only; no background/automatic reconciler), explicit boundaries materialize when the effective control changed or an open row exists, and startup's existing explicit-boundary refresh may resolve open refresh rows before warning about those that remain. **At wave 4 only the MCP catalog projection was outbox-backed**; wave 6 adds the tool active-directory projection (below); other cross-store writes, outbox pruning, a UI and background/automatic reconciler retry remain pending. **Phase 2 file-store slice (wave 5, 2026-12-28):** the console secret store (read/write/delete/health) and the tool artifact store (manifest validation + candidates/active; active dirs gain the `sync_tool_active` outbox projection in wave 6) move from `console/launcher` to `console/durable`; server registries/tool control/mcp registry call durable; the security gate scans `@fs.`/`@afs.` writes and allows durable writes in retention/catalog/secret/tool stores; production files are **94** and the tests move with the modules (launcher **146**, durable **37**; MoonBit **831** unchanged); no schema/API/route/audit/WIT change. **Phase 4b — tool active-directory outbox + DB-first revoke (wave 6, 2026-12-28):** a second outbox action `sync_tool_active` (target `tools/active`) is enqueued alongside `refresh_mcp_catalogs` on `activate_tool`/`revoke_tool` (two rows in one transaction; either insert failing rolls the mutation back; schema stays **v7**); `console/durable/tools.mbt` adds validated candidate read (operator grant no longer reads candidates directly in the server) and full idempotent active-dir sync from DB active tools + candidates (requires candidate manifest name == desired DB name; mismatch is a per-tool error, others proceed, last-good preserved; removes stale/orphan/hidden entries, preserves last-good on per-tool failure); revoke is **DB-first** (DB failure leaves dir untouched; committed revoke with sync failure keeps the revoked fact, removes the tool from the catalog when its refresh succeeds and leaves a failed sync row for startup/reconcile; residual stale-dir risk documented); startup syncs active dirs before the existing lazy toolhost rule, materializes catalogs, resolves open rows for both actions and then warns; the reconciler handles both actions (load/sync failures are 200 failed facts, only outbox-table errors 500; no facts/grants/toolhost/audit/journal changes, no toolhost start/stop); a process-local `@async.Mutex` (`tool_active_lock`) serializes grant/auto/revoke/reconcile/startup DB commits + candidate/pre-materialize + active-dir sync + `sync_tool_active` marks (concurrent double grant → one 200 / one 409; failed-activation rollback is DB-derived, never a blind remove, preserving other active tools and removing the pending orphan; stale snapshots cannot overwrite newer commits; single console process); residual: last-good bytes may still be served by hot reload while repair fails and non-not-found lstat errors are treated as absent (host FS EACCES/EIO edge); warning text now `retries host-owned projection writes (MCP catalogs, tool active dirs)`; tests **849** MoonBit (+16 over wave 5: db +1, repo +1, durable +5, server +9; console **560**: server **104**, db **58**, repo **3**, durable **42**, launcher **148**) / shell **1931** / Node **151** unchanged; production files **94**. Still pending: the **remaining main file store** in `console/launcher` (uploads/sources/workspaces/snapshots/declared-artifact manifest/human files/Git seeds/projects/push/skill bytes), tool manifest validation placement (moved with the store, not into core), other cross-store projections' outbox rows, outbox pruning/UI, a journal UI, the Postgres seam + target repository/runtime ports, and the rest of Phase 4 (background/automatic reconciler retry deliberately none). **Agent bash basics closure (2026-12-28):** the prompt now states what the host enforces — each `exec` is a fresh `bash -lc` in the task workdir (`$PWD`, and `$LIMES_WORKDIR` on the local runtime), `cd`/exports do not persist, stdin is `/dev/null`, `timeout_s` defaults to 120, combined output is capped at 1 MiB with a truncation marker and ends with `[exit N]`, a shell or agent task's `workdir` must stay inside the task workdir (relative, or absolute within it; created if missing; `..` and symlinks refused) and a shell task's log path is shown as `$LIMES_SESSION_DIR/log/tasks/<id>.out`; a plain or batch command that hits its deadline keeps the output printed before it plus `[killed after Ns timeout]` and exit 124 (matching `execute-until`/OpenSandbox); plain/batch commands close stdin; `background:true` on `exec` is a plain shell task and `stop_on`/`hang_s`/`stream` with it are rejected instead of silently dropped; unsupported fields are now refused rather than ignored (`exec`/batch `workdir`/`env`; batch/task/done stop fields; top-level batch `background`; mixed background/foreground batches; task `background`/`env`; non-spawn task `workdir`; non-boolean `background`; non-string `workdir`; watch fields on batch/task/background are refused by presence, while `background:null`/`workdir:null` stay absent); a local shell task that hits its `timeout_s` still ends `Cancelled` but its log ends with `[killed after Ns timeout]` and the task ledger/journal record `timed_out: true` (absent for a cancel or person stop; `task all`, like poll/wait/cancel, records terminal journal facts; a remote provider's timeout is provider-side); `task all` names a finished shell task's log once and `journal` `task.requested` carries the requested `workdir` (null or string; local shell `exec_log` and agent child command facts carry the resolved directory, remote provider `cwd` is not recorded); task workdirs are constrained so bwrap cannot be made to bind the session root or another host directory (bwrap also refuses a workdir that is the session root, inside it, or a symlink; a nested CLI `LIMES_HOME=$work/.limes` is hidden with a fresh tmpfs while `memory/`, `log/tasks/` and `skills/` are bound back inside — when `LIMES_HOME` *is* the workdir the private home trees (`sessions/`, `human/`, `audit/`, `files/`, `uploads/`, `workspaces/`, `ephemeral/`, `mcp/`, `tools/`) are hidden with tmpfs and `console.db*`/`host-bridge.json` are replaced with `/dev/null`, while the model's own files in the workdir stay visible — a workdir entry named like one of those private trees/files is treated as host state and hidden, so keep `LIMES_WORKDIR` separate from `LIMES_HOME` for a clean tree); the prompt/errors state capabilities, bounds and facts rather than workflow advice, and the shell contract's model/environment split is the [Freehand check](docs/architecture.md#agent-shell-contract); remote shell tasks take an absolute POSIX sandbox `workdir` (trimmed, must start `/`; relative/Windows paths refused) and pass it as provider `cwd` (OpenSandbox; no local containment/creation, and the provider's env/timeout state/log URL may differ); tests **850** MoonBit (wasm **117**, js **111**, native **622**; console **560** unchanged) / **266** Rust / **1979** shell checks. Still open: console sessions use only the minimal root loop (no harnesses/sub-agents/sandbox selection), providers have no default model, stable timeline ids (both clients reconcile by content today), a browser Audit view/filters, narrow concurrency races, some post-mutation audit re-reads, and live Windows/macOS/Kiri/K8s/external-MCP runs. [Release notes](docs/releases/v0.21.2.md) |
| checks | on main after v0.21.2: **1979** offline shell checks, **266** Rust tests, **850** MoonBit tests (offline and key-free); plus **111** UI js tests / **1,593** wire assertions, **151** Node bridge/launcher tests (151 pass on POSIX; 138 pass + 13 POSIX-only skips on Windows under Bun; CI runs `node --test`), golden **43/43** and **37** ADRs — see [Verification](docs/verification.md) |
| images | `ghcr.io/xudaotutou/limes` (runtime: static host, MCP/audit, dynamic-musl gateway, harness components), `ghcr.io/xudaotutou/limes-console` (console + browser UI + `git`) and `ghcr.io/xudaotutou/limes-toolhost` (dedicated toolhost: static `limes-toolhost` + `moonrun`, no compiler or key); the `limes-toolhost:dev` local tag is the same Containerfile; the `limes:code-moonbit` builder is dev/CI-only and not published. [Deploying](docs/deploy.md) |
| licence | Apache-2.0 |

## What it is

- **One loop, loadable harnesses.** The agent loop, memory policy and time budget live in a
  MoonBit WebAssembly component (`kernel/loop/`), not in the host. A harness is a thin component
  giving that loop a policy: `minimal` and `plan` ship as the supported pair; `code`, `verify`,
  `research` and `code-moonbit` are experimental, opt-in profiles. Every harness has the same
  **five typed imports** (`work`, `control`, `memory`, `llm`, `state`) and **zero WASI**, so
  choosing a harness cannot buy a capability. The model names a harness when it delegates; a
  task's root loop is still the person's launch choice ([ADR 0008](docs/adr/0008-harness-selection.md)).
- **The host supplies capabilities, not decisions.** The Rust `limes` host runs commands,
  persists the transcript, calls the model through the gateway and meters spend. It does not
  parse model text, choose strategy, hold the provider key or approve commands.
- **One task, one boundary.** One root session per process; a session tree lives in that
  process; several tasks are several deployments, never a scheduler. Each task is an agent
  container/Pod plus an optional sandbox (`LIMES_SANDBOX=local|auto|opensandbox`; the local
  bwrap form is active, the OpenSandbox provider client is mock-tested and deferred). Commands
  are ordinary `bash -lc` in a hardened, throwaway container.
- **The provider key never enters the agent.** It lives in a gateway sidecar sharing only the
  agent's network namespace: the console owns the provider registry and leases one provider to
  the gateway, which injects it and forwards model calls. The gateway runs no commands and
  makes no task decision ([ADR 0003](docs/adr/0003-isolation-gateway.md)).
- **A console, not a second runtime.** The MoonBit console serves the browser UI, reads session
  files through `console/session`, starts sessions through a launcher, and owns control-plane
  facts in one SQLite WAL database, `<home>/console.db` (schema v7) via the sixth console
  package `console/db`. Since v0.21.0 the console also owns the person-managed provider, MCP,
  skill and toolhost registries and a console-owned secret store (secret values are files
  outside the DB; `console.db` stores references only), while session records, transcripts,
  the usage ledger, human-channel files, repo seeds, snapshot/tool/skill bytes and catalogs
  stay files ([ADR 0032](docs/adr/0032-sqlite-wal-control-plane-store.md),
  [ADR 0035](docs/adr/0035-person-console-registries-and-toolhost.md),
  [ADR 0036](docs/adr/0036-console-audit-detail.md)).
- **Files in and out.** Uploaded files become read-only sources; a session works in an ephemeral
  copy and keeps outputs, pinned files, declared artifacts, or **human files** attached from the
  composer; **Git repository** and **Project** sources, patch export and person-initiated push
  are supported. On a local host, the P2 host bridge lets the person **Open a folder…** (native
  picker → snapshot) and **Save to folder…** (plan → explicit overwrite confirmation → atomic
  write). There are no host mounts, no live sync, and no folder path in the console/DB/audit
  ([ADR 0031](docs/adr/0031-session-file-io-sources-workspace-artifacts.md),
  [ADR 0034](docs/adr/0034-local-host-bridge.md)).
- **Tools are Wasm artifacts, not kernel imports.** In the `limes:code-moonbit` builder image a
  model builds a tool with `limes-forge` and explicitly proposes it via `limes_control` /
  `tool.propose` (an MCP tool on the console, reached through `limes-mcp → gateway → console`).
  The console validates it; pure-compute tools auto-activate, while capability requests wait
  for the person's grant in the console's **Proposals** view (or `/api/tool-proposals`). A
  DB-free `limes-toolhost serve --tools-dir <home>/tools/active` serves active tools at
  `/mcp/<name>`; locally the console runs it as the managed `limes-toolhost` container from the
  dedicated image. There is no typed `tools` import, no automatic capture, and the manual
  `limes-toolhost register` path stays for external MCP servers
  ([ADR 0029](docs/adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md),
  [ADR 0033](docs/adr/0033-model-proposed-tool-sedimentation.md), [MCP](docs/mcp.md)).
- **Person-managed registries and skills.** The console's **Providers**, **MCP**, **Skills** and
  **Toolhost** views (APIs `/api/providers`, `/api/mcp-servers`, `/api/secrets`, `/api/skills`,
  `/api/toolhost`) manage the person's configuration from the browser. Provider and MCP
  credentials are write-only: values live in the console's secret store, the DB holds only
  `credential_ref` ids, and an MCP server may be stored with an empty tool list; **Discover
  tools** (`POST /api/mcp-servers/{name}/discover`) probes the saved server (`initialize` →
  `tools/list`, JSON or SSE, paginated) and saves the discovered list, while adding/editing the
  server still makes no network probe. Skills are imported from a Git repository by the person and mounted read-only at
  `/skills`; the host indexes them per run and never injects them into the prompt
  ([ADR 0035](docs/adr/0035-person-console-registries-and-toolhost.md),
  [Skills](skills/README.md)).
- **Evidence, not logs.** Every model call is a hash-chained line in the gateway's
  `usage.jsonl`; every command is a chained line in `<session>/exec.jsonl`; `limes-audit verify`
  recomputes both. `meta.json` is a display convenience and the transcript is the model's
  memory — memory is not evidence ([Audit](docs/audit.md)). The loop never trims or deletes the
  transcript; on a provider context overflow it retries with a bounded request view (system +
  recent messages) and a factual note, leaving the file to the model; if that bounded request
  also overflows, the run fails with the typed error and memory is still kept
  ([Freehand check (agent loop)](docs/architecture.md#freehand-check-agent-loop)).

What it refuses on purpose: a scheduler, per-command approval or policy, hidden prompt policy,
automatic capture of model behaviour, a compactor that rewrites the model's memory, a plugin
marketplace for loops, host mounts/live folder sync, and arbitrary host paths. The gate for
dangerous actions belongs in the environment — no credential, no route, a throwaway workspace —
not in the harness.

## Quick start

### Containerized local console

The Linux host entry bootstraps the console container and starts sessions through the socket
launcher; Windows/Kiri and macOS use `tools/limes-launcher` for the same container (`up`/`down`/
`status`; macOS keeps console state in a Docker volume). The console image is
`limes-console:dev` (local default, slim: no `kubectl`); the Kubernetes image is `limes-console-k8s:dev` / the published GHCR console image (full, with `kubectl`).

```sh
just moon-console              # build the console bootstrap
just image && just console-image && just image-toolhost   # limes:dev, limes-console:dev, limes-toolhost:dev
./build/console/limes-console setup   # probe runtime/socket, check images, write config, create the secret dir
./build/console/limes-console start   # start the console, print URL + one-time token, open browser
./build/console/limes-console down    # stop and remove the owned console and toolhost containers
```

`setup` no longer asks for or writes a provider key: the person adds providers, MCP servers,
skills and secrets in the console's **Providers**, **MCP**, **Secrets**, **Skills** and
**Toolhost** views (plus the **Retention** view for prune reports).
`start` blocks by default (`--detach` leaves it running for `down`); the bridge for **Open a
folder…** / **Save to folder…** starts automatically on a local host (`limes-console bridge` is
the host-owned subcommand). `setup` probes **kiri, docker, podman** in order; an explicit
`--runtime` never falls back. State defaults to `$LIMES_HOME` or `~/.limes`; config lives
separately under `~/.config/limes` (`config.json`, optional `git.token`, `secrets/`), and the
secret store is mounted read-write at `/config/secrets` into the console only. The console
manages the local `limes-toolhost` container from `limes-toolhost:dev` (released as
`ghcr.io/xudaotutou/limes-toolhost`) and reports its real status in the **Toolhost** view. The
console is **single-person** (`LIMES_PERSON_LABEL`, default `person`) and root-equivalent
through the mounted runtime socket, with no TLS in the process — expose it only behind a proxy
you trust. Full guide: [Local-first console](docs/local-first.md),
[Operations](docs/operations.md), [Console on Windows and Kiri](docs/kiri-local.md), and
[tools/limes-launcher](tools/limes-launcher/README.md#macos-docker-desktop-orbstack-colima) for macOS.

### One session with Compose

```sh
just image                                   # build limes:dev once
export LIMES_API_KEY=sk-... LIMES_MODEL=<model>
docker compose -f deploy/compose.yaml up     # one session; it ends by itself
```

The session summary and exit code are printed; the workspace is in `workspace/`, while the
session record lives in the separate `limes_state` volume. Two containers share one network
namespace: the agent runs commands with no credential, the gateway holds the key. This is the
console-less path: `LIMES_API_KEY` remains only for Compose/manual gateway deployments. A
toolbox image with Jujutsu (`just image-toolbox`) is available for local version control
without git or a remote. See [Deploying](docs/deploy.md).

### Kubernetes

```sh
kubectl --context <context> create secret generic limes-credentials --from-literal=provider-key="$LIMES_API_KEY"
kubectl apply -f deploy/kubernetes.yaml
kubectl logs -f limes-session -c agent
```

For a long-lived console deployment, use the Kustomize overlays in `k8s/` and
`deploy/console.yaml`; state, WAL and the host-bridge boundary follow [Deploying](docs/deploy.md)
and [k8s/README.md](k8s/README.md). The host bridge is local-only: K8s/remote consoles report
`host_bridge: null`. **K8s toolhost management and skill delivery are out of scope**
(ADR 0035): the K8s overlays keep the separately applied toolhost example and skills
ConfigMap shape, while the console's DB registries apply wherever the console runs. K8s
supports console provider leasing without a key Secret, and the console secret store is the
dedicated `limes-console-secrets` PVC mounted at `/config/secrets` (an init container owns and
chmods it for uid 1000; back it up with `console.db`).

### Offline development and tests

```sh
just check          # offline: shell suites, Rust tests, MoonBit tests, security/docs gates
just bridge-test    # P2: built Linux host bridge E2E with a scripted picker (also in just check)
just host-agent "write a hello world in Go and run it"
```

A scripted model replays a session with no key (how the suites run):

```sh
printf '%s\n' '{"action":"exec","shell":"printf '\''hi\n'\'' > out.txt","timeout_s":10}' \
  '{"action":"done","summary":"wrote out.txt"}' > /tmp/mock.txt
LIMES_MOCK=/tmp/mock.txt LIMES_AGENT_COMPONENT=$PWD/build/components/limes-agent.component.wasm \
  ./target/release/limes run "write a greeting"
```

`limes doctor` reports the component, harness set and process isolation; `limes sessions` lists
what a machine has run; `limes watch` follows a live session. Build setup and the repository
layout are in [Development](docs/development.md); the exact test coverage is in
[Verification](docs/verification.md).

## Architecture

```
host machine
 └── rootless, hardened containers                                   ← boundary 1: OS
       ├── agent container (limes:dev, or limes:toolbox for jj)
       │     ├── limes (Rust; wasmtime 51)                           ← boundary 2: system host
       │     │     capabilities only; one root session per process
       │     └── MoonBit components: loop + harnesses                ← boundary 3: logic host
       │           five typed imports, no WASI
       └── gateway container (shares only the agent's netns)         ← boundary 4: credential
             holds the leased provider key, forwards model calls, runs no commands
```

A session's commands run in a throwaway workspace, in their own process group with a deadline
that kills the group and a subreaper sweep for escapees (and, where available, a bwrap
user+PID namespace). The **console** is a separate container in every deployment shape. The
full contract — all five imports, a turn's flow, the meter, and the console/launcher seam — is
in [Architecture and contract](docs/architecture.md); the boundary rationale is
[ADR 0002](docs/adr/0002-rust-host.md), [ADR 0004](docs/adr/0004-execution-boundary.md) and
[ADR 0009](docs/adr/0009-execution-sandbox-split.md).

The browser and HTTP API share one door: the console's single bearer token
(`LIMES_CONSOLE_TOKEN`; `LIMES_PERSON_LABEL`, default `person`, labels the person) authenticates
`/api/*` and the static UI. The terminal door needs no service: a session is a directory and
one process owns it. See
[the control plane](docs/architecture.md#the-control-plane-three-doors-one-data-model).

## Security posture

The boundary stack is ordered by leverage; each layer fails differently.

| # | layer | here | if it fails |
|---|---|---|---|
| 1 | **credential lifecycle** | the console owns provider/MCP credentials and leases them to a gateway the sandbox cannot read; the P2 host-bridge token is loopback-only and revealed only to an authenticated `/api/host`; nothing else long-lived is meant to be present | a key outlives its purpose, or is too broad |
| 2 | **reachability** | one workspace mounted, no `$HOME`, no runtime socket; `scripts/workspace-scan.sh` reports secrets before a run (`STRICT=1` refuses); host-bridge snapshot walk skips VCS/build dirs and secret patterns with no override | a `.env`, an `.npmrc`, a token in `.git/config` |
| 3 | **container** | rootless, uid 1000, no capabilities, read-only root filesystem | shared kernel: stops namespace-level damage, not everything |
| 4 | **availability limits** | `--memory`, `--cpus`, `--pids-limit` | none of these is a leak control; they keep the host up |

`LIMES_AGENT_SHA256` pins the run's own component. The console is single-person and
root-equivalent through the mounted runtime socket; Kiri is root-equivalent too (`--user` selects
the in-container uid, it does not make Kiri a strong boundary). The P2 host bridge is started
only by the local host entry, binds loopback, refuses browser-supplied paths, and keeps grants in
memory; no folder path, grant or token enters `console.db`, audit or logs. The console secret store lives in the config directory outside `$LIMES_HOME`
(`/config/secrets` in the container) and is never mounted into a session, so provider/MCP
secrets share the config/DB backup and protection rules. The console server stays read-only
and never learns a folder path. See
[ADR 0005](docs/adr/0005-security-posture.md), [ADR 0030](docs/adr/0030-containerized-console-and-socket-launcher.md),
[ADR 0031](docs/adr/0031-session-file-io-sources-workspace-artifacts.md),
[ADR 0034](docs/adr/0034-local-host-bridge.md), and [Limitations](docs/limitations.md).

## What's implemented

| area | state |
|---|---|
| runtime | loop + `minimal`/`plan` harnesses; model-picked harness at delegation; whole-task delegation; streaming commands and early stops; tree-wide spend ceiling; background tasks/sub-agents; durable journal and resume; async WIT; local bwrap sandbox; provider SPI with mock-tested OpenSandbox client; provider layer (OpenAI/Anthropic shapes, retries, typed errors). Experimental `code`/`verify`/`research`/`code-moonbit` harnesses are opt-in and not bench-gated. |
| control plane | containerized MoonBit console (eight packages: `src`, `server`, `core`, `launcher`, `session`, `db`, `repo`, `durable`); socket/K8s/legacy launchers; SQLite WAL `console.db` schema v7 (v1–v4 tables plus the v5 person-managed providers, MCP servers, skills, secret metadata and toolhost singleton, the v6 `console_audit.detail` target column, and the v7 `outbox` table/index) with one-time legacy import; single-person auth (`LIMES_PERSON_LABEL`); session list/timeline/composer; model/loop and subtask display; **Providers**, **MCP**, **Skills**, **Toolhost**, **Secrets**, **Retention** views over `/api/providers`, `/api/mcp-servers`, `/api/secrets`, `/api/skills`, `/api/toolhost`, `/api/retention` (per-session provider override in session detail; write-only credentials, metadata-only secret list/delete plus value-file health (`available`/`problem`), provider `enabled`/`api_tags`/`anthropic_version`/`credential_health`); per-session catalogs; read-only `GET /api/tools`, `/api/tool-proposals`, `GET /api/audit` (schema-v6 target detail), `GET /api/sessions/{id}/journal` (read-only durable facts), `/api/outbox` (`GET,HEAD` facts; `POST /api/outbox/reconcile` person-triggered) and `/mcp`; **storage layers (ADR 0037)**: `console/core` off `console/db` and **filesystem-free** (audit/catalog/secret-read ports), `console/repo` repository layer + outbox read/mark use cases (server/launcher direct `@db` 0/0; was 131/28), `console/durable` read model + `GET /api/sessions/{id}/journal` (the read model is GET-only facts, no audit/advice) + retention/MCP-catalog/usage-ledger/full secret store/tool-artifact store adapters (wave 5 moves secret read/write/delete + tool candidates/active out of launcher), layer gate `scripts/check-console-layers.sh` (7 `ok`, **94 production files / 8 manifests**; security gate scans `@fs.`/`@afs.` and allows durable retention/catalog/secret/tool writes), person-triggered console continuation via host `--resume`, managed-toolhost durable `<home>/tools/state`, **schema-v7 transactional outbox + MCP-catalog reconciler first slice** and the **wave-6 tool active-directory projection + DB-first revoke** (same-tx enqueue for six facts; tool activate/revoke enqueue refresh + `sync_tool_active`; explicit-boundary materialization/sync; facts API; startup sync + warning only; no auto retry; startup sync runs before the existing lazy toolhost rule; stale revoked-dir residual risk); remaining main file-store split (uploads/sources/workspaces/snapshots/declared-artifact manifest/human files/Git seeds/skills bytes), other cross-store projections' outbox rows, tool validation placement, outbox pruning/UI, journal UI, Postgres seam + target ports and the rest of Phase 4 pending |
| files & host bridge | P0/P0.1/P1a/P1b/P2 of ADR 0031: uploaded sources, `outputs/` and pinned artifacts, declared `outputs/artifacts.json`, human files on `/human/files`, Git repository sources, Projects/`project.md`, patch export, person-initiated push, explicit **Run commands** consent, and the local-only host bridge (**Open a folder…**, **Save to folder…**); no PR/`gh`, SSH, force push, zip bundle, live checkout, host mounts or live sync; P3 connectors pending |
| tools | Wasm tool loop closed: `limes-forge` builder, manifest/digest verification, model-proposed `tool.propose` + capability grants, **Proposals** UI, directory-serving toolhost, `limes-mcp` bridge, manual `register`/external MCP path; no typed `tools` import, no auto-capture/deopt/executor routing/workspace tools; Phase 2 capability v2/partial grants/secret broker/versioning pending |
| UI | MoonBit + luna single ES module; all views on the Luna CSS **Style API** with a 1,831 B base/token page layer and one generated `#luna-css` sheet; mounted once and updated fine-grained through shared reactive components (`ui/src/components.mbt`; no root whole-page `render_to`); Proposals, P2 folder panels, and the v0.21.0 Providers / MCP / Skills / Toolhost / Secrets / Retention views plus the session provider control included |
| evidence | hash-chained gateway `usage.jsonl` and per-session `exec.jsonl`; independent `limes-audit`; `meta.json` and transcripts are convenience/memory, not evidence |
| deploy | Alpine runtime + console images, dedicated toolhost image (`ghcr.io/xudaotutou/limes-toolhost`; local `limes-toolhost:dev`), Compose/K8s/OpenSandbox profiles, builder image, Kiri/Windows and macOS host entry; CI/release in four parallel jobs each, with tags running only `release.yml`; K8s toolhost lifecycle/skills out of scope this iteration |

## What's next

v0.21.0 ("person, not operator") moved providers, MCP servers, skills and secrets into the
console and made the local toolhost console-managed; **K8s toolhost lifecycle and skill
delivery are the explicit follow-up** (a later ADR). The **next main track remains security
and evidence** (egress control, tamper-evident evidence, a gateway spend ceiling, short-lived
credentials), with the local sandbox as the active runtime track; **P3 connectors/object
storage** follow the security track, and the workspace-files/executor contract comes later.
Tool-plane Phase 2 items (capability grammar v2/partial grants, workspace tools,
`value_ref`/secret broker, version upgrade), automatic/background MCP discovery, MCP
resources/prompts, OAuth refresh and SQLite Phase 2/3 are trigger-based/future; **storage layers
remaining** ([ADR 0037](docs/adr/0037-durable-and-sqlite-layers.md): the **remaining main
file-store split** out of `console/launcher` (wave 5 moved the secret store and tool artifact
store to `console/durable`; uploads/sources/workspaces/snapshots/declared-artifact
manifest/human files/Git seeds/skills bytes remain), tool manifest validation placement, a
journal UI, the Postgres seam + target ports for the remaining file stores, and the rest of
Phase 4 — outbox rows for other cross-store projections, outbox pruning, a UI and
background/automatic reconciler retry) follow in named phases — the read model + journal API, the
`console/repo` layer, core's filesystem closure (durable retention/catalog/usage/secret-read
adapters behind ports), the schema-v7 outbox + MCP-catalog reconciler first slice, the
wave-5 secret/tool-artifact durable move and the wave-6 tool active-dir outbox + DB-first
revoke are in; PR/`gh`, SSH, force push, zip bundles and marketplace/OCI signing are
deferred. Frontend/CI follow-ups (static CSS precompile, JS minify/split, Playwright visual
pass, cache/branch-protection tuning) are non-blocking. **Refused by design:** a scheduler,
per-command approval/policy, hidden prompt policy, automatic capture of model behaviour,
per-user RBAC and a loop marketplace. The order and revisit triggers are in
[Roadmap](docs/roadmap.md); what is not solved is in [Limitations](docs/limitations.md).

## Documentation

**Get started**

| doc | what it covers |
|---|---|
| [Local-first console](docs/local-first.md) | build/run the containerized console, socket launcher, config/secrets, person-managed Providers/MCP/Skills/Toolhost/Secrets/Retention views, state layout, files/outputs, the P2 host bridge, tools and troubleshooting |
| [Deploying](docs/deploy.md) | Compose, Kubernetes, OpenSandbox profiles, toolbox, builder/toolhost/console images |
| [Operations](docs/operations.md) | day-2 operation: sessions, moving them, files/outputs, host bridge, `console.db`, gateway, tool loop, commands |
| [MCP](docs/mcp.md) | external and Wasm tool artifacts, DB-managed MCP servers/catalogs, write-only credentials, model-proposed tools, console-managed toolhost, `limes-mcp` |
| [The console](console/README.md) | MoonBit control plane, API, schema v7 registries/outbox/secret store, file store and write ownership, auth, launcher backends |
| [The browser UI](ui/README.md) | token bootstrap, build, CSS architecture, fine-grained components, Proposals view, P2 folder flows, Providers/MCP/Skills/Toolhost/Secrets/Retention views, tests |
| [The gateway](gateway/README.md) | the credential sidecar, provider/MCP leases, its two build artifacts, TLS/libc notes, HTTPS smoke |
| [Console on Windows and Kiri](docs/kiri-local.md) | `tools/limes-launcher`, Kiri socket/paths, limits; macOS uses the same Node entry |
| [Archive](archive/README.md) | parked Kiri/K3s single-node channel (scripts, overlays, guide) and legacy host-CLI launcher documentation — not built or tested |
| [The optional edge](edge/README.md) | OpenAI/Anthropic, ACP, A2A and Agent Skills adapters over the console API |
| [Skills](skills/README.md) · [The human side](human/README.md) · [Launcher](tools/limes-launcher/README.md) | the read-only skill catalog; the one file a person writes; Windows/Kiri and macOS host entry |

**Understand, verify, operate**

| doc | what it covers |
|---|---|
| [Architecture and contract](docs/architecture.md) | the four boundaries, control plane, five imports, a turn's flow, the meter |
| [Async WIT, in depth](docs/async-architecture.md) | what the async ABI changed, measured, and its limits |
| [Audit](docs/audit.md) | the hash-chained ledger and exec record: what they prove and do not |
| [Verification](docs/verification.md) | what the **1979** shell checks, **266** Rust tests and **850** MoonBit tests cover, plus UI wire, Node, golden and P2 layers |
| [Benchmarks](docs/benchmarks.md) | the polling tax, four harnesses on one model, and the three-arm experiment |
| [Limitations](docs/limitations.md) | what is not solved, the measurement that shows it, and deliberate non-goals |
| [Roadmap](docs/roadmap.md) | release by release, what is next, and what is refused |
| [Wasm workloads](docs/wasm-provider.md) | why in-house Wasm workloads are deferred and the mature-runtime route |
| [Schemas](schemas/README.md) · [Session reader](crates/session/README.md) | cross-language JSON Schemas and the manifest corpus; the Rust session reader (shared corpus with `console/session`) |
| [MoonBit ecosystem](docs/moonbit-ecosystem.md) · [Positioning](docs/positioning.md) · [Renaming to Limes](docs/rename.md) | ecosystem survey; the v0.17-era competition map; name history and migration |

**Build and history**

| doc | what it covers |
|---|---|
| [Development](docs/development.md) | build loop, toolchains, repository layout, UI/CSS and CI/release workflows |
| [AGENTS.md](AGENTS.md) | the map an AI agent reads first: layout, build commands, invariants, tests, docs rules |
| [Release notes v0.21.2](docs/releases/v0.21.2.md) | current tag (MCP Discover tools) plus a post-release-on-main section (schema v6 audit detail/API, K8s secret store, Proposals badge, secret health, storage layers — Phase 1, wave 2 `console/durable` read model + `console/repo`, wave 3 core filesystem closure + durable adapters, wave 4 schema-v7 outbox + MCP-catalog reconciler first slice, wave 5 secret store + tool artifact store moved to durable, and wave 6 tool active-directory outbox + DB-first revoke); [v0.21.1](docs/releases/v0.21.1.md) is the closure/patch release and [v0.21.0](docs/releases/v0.21.0.md) the person-registries feature release; earlier notes are in [docs/releases/](docs/releases/) (v0.18.0–v0.20.0) |
| [ADRs](docs/adr/) | decisions 0001–0037: boundaries, console, tool plane, session files, SQLite store, local host bridge, person-managed registries and toolhost, audit target detail/read API (0036), durable/SQLite storage layers (0037) |

## Licence

Apache-2.0. `NOTICE` carries the attribution and bundled third-party licences; the patent grant
is part of the licence. `kernel/async-core/` (MoonBit's async runtime) keeps its own Apache-2.0
headers; the host embeds wasmtime (Apache-2.0 with the LLVM exception). Both are compatible with
the project licence and both notices are in `NOTICE`.
