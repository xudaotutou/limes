# Roadmap

Done, in the order it happened: one entry per tagged release, saying what changed the shape of
the project and linking the document that argues it. The prototypes before the first tag are not
in here; [ADR 0001](adr/0001-kernel-boundary.md) and [ADR 0002](adr/0002-rust-host.md) record what
they settled. Then what is actually next, then what is refused on purpose.

## v0.6.0 — one runtime, and async imports

The POSIX shell driver was removed: `limes` is the only runtime, one session per process, and
`sessions`/`show`/`ship`/`adopt`/`kernel`/`doctor` moved into it, including moving a session
between nodes with per-file hashes. The agent's WIT imports became `async func` served by one
tokio runtime, so a turn no longer blocks the host (two 1 s commands: 2.02 s → 1.01 s —
[async WIT](async-architecture.md)), and `execute-many` lets the model batch independent commands
in one reply. Background commands got the lifecycle they still have: the model holds a handle and
the host owns the process. A deadline now kills the command's whole **process group** (SIGTERM,
250 ms grace, SIGKILL), so a timed-out `make -j` cannot keep writing after the model was told it
stopped.

## v0.7.0 — the person can talk back

A person could start a session but not answer one. `control` added the human channel, the
transcript learned `[human] ...`, and a session reads its inbox at a turn boundary. The `meter`
gave the model the cost number Freehand's paper says it has, and a cleared transcript is honoured
instead of echoing stale context. Sub-agents arrived opt-in with a workdir each and one registry
per session — off in the environment, on by a flag, because an inherited variable must not start a
second model loop. **Process ownership** landed here: the host became a child subreaper and
sweeps anything reporting it as parent but belonging to no command, so a `setsid` escapee is killed
and reaped instead of leaking.

## v0.8.0 — the key leaves the sandbox

A measurement ended the "the container is enough" assumption: the model could read
`ORBIT_API_KEY` from its own `env` — and after the variable was dropped, from `/proc`. The key
moved to a gateway sidecar that shares only the network namespace, so the container is a trust
boundary again ([ADR 0003](adr/0003-isolation-gateway.md)).

**One task lifecycle** now serves background commands and sub-agents — spawn, poll, wait, cancel —
created on first use rather than with the session, and a stale signal no longer outlives its
process. The four-harness benchmark comparison landed too, which is where the polling tax this
harness pays got named ([benchmarks](benchmarks.md)).

## v0.9.0 — the gateway in MoonBit, and an image you can pull

The credential gateway was rewritten in MoonBit, because the language boundary is a trust
boundary. The first tag published an image to ghcr.io with provenance; Compose and a Kubernetes
Pod became the two deployment files; and the security posture became a written stack rather than a
feature list ([ADR 0005](adr/0005-security-posture.md)). A task's outcome started being appended to
`log/tasks/index.jsonl` as it happens and replayed on resume, so a restart turns "unknown task"
into "exited 0 at log/tasks/3.out" instead of leaving a crashed sub-agent saying "running".

## v0.9.1 — MIT, with the Apache copy the vendored runtime needs

The project was MIT; the vendored MoonBit async runtime is Apache-2.0, so its licence and
per-file headers ship beside it rather than being absorbed.

## v0.10.0 — one reader, and the forgery hole closed

`limes-session` became the one crate that reads a session layout, for the terminal and the
console that was coming. The security work is the important part: a model could speak in a
person's voice (`echo '{"pwned":1}' >> "$ORBIT_INBOX"`), so the inbox variables were stripped from
the command environment, the human directory became a read-only mount with one owner, and session
state moved off the workspace volume. The skills catalog and the gateway ledger started here; a
luna spike proved a browser UI could render and react in a real DOM.

## v0.11.0 — the control plane ships

The console: a JSON API that lists, reads, messages and stops sessions and cannot be talked into
spending money, with a `Launcher` for `local` (podman/docker), `k8s`, and `none` so a read-only
deployment still works ([ADR 0006](adr/0006-console-control-plane.md)). A multi-user identity
layer (alternate authentication modes and per-owner access control) shipped in this release; it
was removed on 2026-12-16 — the console is single-operator now, with one shared bearer token,
an operator label, owner attribution and quotas
([ADR 0011](adr/0011-single-operator-console.md)). MCP tools through the gateway, so the client
holds no credential.
The hash-chained ledger with an independent verifier (`verify`/`summary`/`spend`/`export`/`seal`),
and the disposable workspace: `--ephemeral` copies the tree in and returns `workspace.diff`,
`--apply` carries edits back, and only a person can pass it.

## v0.11.1 — a launched session keeps the manifest's properties

A session the console launched kept the hardened container's properties only by coincidence. The
launcher now builds the same mounts and environment the manifests do, so a launched session is not
a weaker session.

## v0.11.2 — the numbers are gated on the chain

`summary`/`spend`/`export` used to report numbers from a tampered ledger with exit 0. They now
refuse to (`--allow-broken` looks anyway), and a gateway call whose line cannot be written is a
500 with the setting named, not a silent 200.

## v0.12.0 — what actually ran

The transcript is the model's memory and `meta.json` is the outcome, so "which commands ran on
this machine?" had no answer but the model's own word. The host now appends one hash-chained line
per command to `<session>/exec.jsonl`, and the same verifier checks it, so an edit breaks at the
line it happened. It is the host's word, not a proof against the model: the file is in a
directory the model can write, and the limitation is written down rather than papered over
([audit](audit.md), [limitations](limitations.md)).

## v0.13.0 — the terminal door

`limes watch` / `say` / `stop`: what the full-screen TUI did, without the full-screen
application, so a machine with no service still has a way in and the same three actions compose
in a pipeline. One function now decides where a person's message goes — the console and the
terminal used to write different files, so a message sent to a console-launched session landed
in a file the host never reads while the terminal said it was delivered.

## v0.14.0 — the browser can start sessions, and the TUI is gone

`POST /api/sessions` and `DELETE /api/sessions/{id}` existed since the launcher landed, but only
curl could reach them. The page got a New-session form and a two-click Delete, and shows the
API's refusals verbatim — a read-only deployment answers 501 and the page says so in the
console's own words. The TUI was deleted in the same release: its reason to exist was being the
only interface, and the browser took one half while `watch`/`say`/`stop` took the other. The
wire test (98 assertions in jsdom) runs in CI.

## v0.15.0 — the command gets its own namespace, and a toolbox

Each command now runs in its own user+PID namespace (`busybox unshare`, +1.38 ms measured), so a
broad `pkill -f` cannot signal `limes` and `ps` shows only that command. A host that forbids
nested namespaces degrades to the shared namespace rather than failing, and `limes doctor` says
which mode is active ([ADR 0004](adr/0004-execution-boundary.md), revision). A separate toolbox
image — the shipped runtime plus jj 0.48.0, deliberately without git or a remote — gives a session
local history without adding tools to the image that ships
([ADR 0007](adr/0007-tools-and-verification.md)). The project licence moved to Apache-2.0, with a
`NOTICE` that carries what is bundled.

## v0.16.0 — the harness is a choice, and the budget is the tree's

The loop became a library and a harness became a policy component over it (`kernel/loop/`,
with `minimal` and `plan` shipping), so the operator loads a named set (`LIMES_HARNESSES`) and
the **model** picks one when it delegates: `work.spawn(kind=agent)` must name a harness, an
unknown or missing name is a refused turn, and a shell task may not name one. Choosing a loop
cannot buy a capability — every harness is loaded with the same linker and the same typed
imports ([ADR 0008](adr/0008-harness-selection.md)). The choice is evidence, not a claim: the
session record carries `harness` plus the component digest, the task ledger names the harness of
every delegated task, `limes doctor` lists the set, and the console shows the loop on the
session and on each subtask.

The ceiling moved from the process to the tree: every agent under a session charges one counter
(`crates/host/src/budget.rs`), so a sub-agent can no longer spend a budget its parent already used, and
`state.usage().cost-micros` reports what the tree has spent. A resumed session keeps what earlier runs
spent. The same pass removed the provider credential variables from every command's environment.

The experiment this exists for ships as a runner (`bench/harness-arms.sh`: minimal, plan, and
model-chosen) and is honestly labelled unmeasured until it runs against a frontier model. Also
new: `AGENTS.md` as the map an agent reads first, and `scripts/check-docs.sh` in `just check` so
links, page indexing, ADR headers and the published check counts cannot rot silently.

## The contract regrouped: five imports (WIT 0.2.0)

Seven imports became five by pure regrouping: `work` (`executor` + `tasks`), `control`,
`memory`, `llm`, and `state` (`config` + `meter`). The package is `limes:agent@0.2.0`, so a
harness built for `0.1.0` must be rebuilt; the Freehand invariants are unchanged. See the
2026-12-14 update of [ADR 0002](adr/0002-rust-host.md). (The current package is `0.3.0`,
which keeps the five imports and adds the streaming and stop/hang shapes — see #5 below and
[ADR 0027](adr/0027-streaming-observations-implemented.md).)

## Reopened: the command runs in the agent's container, until a deployment opts in

ADR 0004 left the model's commands in the agent's own container and recorded four triggers for
reopening it, with the measured cost of a second sandbox (+96 ms through `podman exec`, +1–3 ms
for a socket design). Two triggers fired — real egress control and a microVM-class platform —
and [ADR 0009](adr/0009-execution-sandbox-split.md) decided the split: the executor becomes its
own boundary, described by the Tier the deployment reaches, and production is K3s with a
gVisor/Kata RuntimeClass.

The first implementation was in-repo: `crates/sandboxd` and `LIMES_SANDBOX=uds`, plus a Compose
profile and its own test suites. It was **removed on 2026-12-13** in favour of a provider —
OpenSandbox behind a thin `SandboxProvider`/`SandboxSession` SPI — because remote isolation,
lifecycle and process supervision are a product's job, not this runtime's. `LIMES_SANDBOX` is
`local|auto|opensandbox`; the local lightweight form is bubblewrap
(`LIMES_LOCAL_SANDBOX=none|auto|bwrap`). The default is still `local`/`none`, and the provider
path is mock-tested only: gates G1–G3 in ADR 0009 are open, so no Tier claim outruns them.
**On 2026-12-20 two lines were deferred**: real OpenSandbox integration (the provider SPI, the
OpenSandbox client and its mock tests stay in the tree), and in-house Wasm workloads
([ADR 0028](adr/0028-wasm-workloads-deferred-adopt-oss.md): adopt a mature open-source runtime
when a concrete need appears). The active execution-sandbox work is the local sandbox; the
active Wasm work is the **tool plane closed loop** (item 1). The **consumer path** (2026-12-19)
keeps the container pair on Kiri/Docker/Podman without K3s and narrows the shell with `bwrap`
inside the agent container; a separate Wasm runtime container is part of the deferred,
mature-runtime route in [Wasm workloads](wasm-provider.md).

## Unified deployment: a containerized console and the socket launcher (2026-12-20)

The console stopped having a host-native path. [ADR 0030](adr/0030-containerized-console-and-socket-launcher.md)
makes the console server run in a container in every deployment shape: on Linux
`limes-console setup`/`start`/`down` and on Windows `tools/limes-launcher up`/`down`/`status`
start the `limes-console:dev` container on `limes-console-net`; single-host sessions are
created only through the generalized **socket launcher** (`LIMES_LAUNCHER=socket`, profiles
`kiri|docker|podman`) over the Docker-compatible Engine API; Kubernetes runs the same image
as a Deployment with `LIMES_LAUNCHER=k8s`. **Soft stop returns on the socket path** through
`kill?signal=SIGUSR1` to the agent container (`limes` is PID 1); K8s stays 501, and the legacy
host-CLI launcher (`local`/`kiri`/`docker`/`podman`) is compatibility only. The toolhost's
local recipe is a container on `limes-console-net` registered at
`http://limes-toolhost:19876/mcp`; the registry file mounts read-only into the console
container. Evidence is the recorded Windows/Kiri E2E plus unit tests with a fake Engine
exchange and the CI-only `tests/console_container_tests.sh`; a Docker-host soft-stop run,
Podman `keep-id` and the root/non-root Linux bootstrap still need a target-machine record
([limitations](limitations.md)). **What remains:** K8s soft stop (an exec/signal helper or an
in-Pod agent), a toolhost sidecar if the operator step is ever automated
([ADR 0018](adr/0018-toolhost-lifecycle.md)), further consolidation of the two host entries,
and live Docker/Podman verification of the Linux bootstrap.

## Session file I/O: sources, workspace, artifacts (2026-12-21)

The console got its file surface: a person can attach files to a new session, the agent works
in the copy-on-write workspace, and deliverables come back as artifacts. **P0 shipped
2026-12-21** ([ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md)):

- **two-step streaming uploads** (`POST /api/uploads` → `PUT /api/uploads/{id}/content`)
  staged under `<home>/uploads/`, materialized before launch into the read-only seed
  `workspaces/<session>/sources/` with host-owned `files/<session>/sources.json` (later moved
  into `console.db`; snapshot blobs stay files — see the SQLite section below); consumed
  staging is cleaned after a
  successful launch, and a launch failure rolls the seed back and keeps staging for retry;
- **workspace and diff views**: the bounded `GET …/workspace` tree,
  `GET …/workspace/file?path=…[&download=1]` and `GET …/diff`, with safe previews (UTF-8 text
  or raster images; HTML/SVG as source text; PDFs download-only) and bearer-header downloads
  through blob URLs;
- **deliverables**: `outputs/` snapshotted lazily into host-owned
  `files/<id>/artifacts/` once a session is not running, plus explicit pin/Keep
  (`POST …/artifacts`); snapshots outlive the working copy and `ephemeral/` pruning;
- **the shell requirement is explicit**: file sessions need `allow_shell: true` (the UI's
  **Run commands** toggle), and the launcher's recorded grant is aligned to `fsRead: true`,
  `fsWrite = allow_shell` ([ADR 0017](adr/0017-tool-artifacts-and-toolhost.md) update);
- **Kubernetes parity**: `LIMES_LAUNCHER_STATE_PVC` makes the session Pod's `/work` a
  read-only `persistentVolumeClaim` from `subPath: workspaces/<session>`, while the console
  mounts `/state/workspaces` and `/state/ephemeral` from the same claim; the host file facts
  under `files/<session>/` stay on the console's own `/state` PVC (not shared with the Pod).
  Without the claim `GET /api/host` reports `files: false` and uploads or a create with
  `sources` are refused with 400 and a clear message (K8s without the claim; the read-only
  `none` launcher keeps its 501 for create);
- **evidence**: package tests for the file store, routes, previews, traversal, limits and
  K8s manifest shapes; the 43-case golden harness is unchanged (the tool-first
  `launcher/local_create_idempotent` case keeps `fsWrite: false` because `allow_shell` is
  false there); a container-smoke files phase in CI; docs and
  operator/architecture/limitations updates.

**P0.1 (Freehand review fixes, same day)** followed: host file facts moved out of the
agent-writable session record into host-owned `<home>/files/<session>/` (local `/state` is
read-only to the agent; K8s keeps `files/` on the console's own PVC, not the shared claim),
and shell consent became explicit (attaching files never ticks **Run commands**; the person
ticks it and Create is blocked until they do; removing the last file resets it). The durable
rules from that review are the **Freehand check** in
[ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md). The file-facts metadata
was later moved into `console.db` (next section); snapshot bytes stayed files.

**What remained after P0:** P2 the local-only loopback host bridge for native folder pick and
"Save to folder" (shipped later in v0.20.0 — see
[the P2 section](#v0200--local-host-bridge-p2); `GET /api/host` carries
`host_bridge: {"url","token"} | null` from then) and P3 connectors. No host mounts, no live
folder sync and no mid-session source changes in P0/P1a/P1b (or P2); a tool-first file path
needs a workspace-files MCP capability with enforced `fsRead`/`fsWrite`, not a typed import.
**P1a** (human files and model-declared artifacts) and **P1b** (Git sources, Projects, patch
export and push) shipped the same day, below.


## SQLite WAL control-plane store: Phase 1 `console.db` (2026-12-21)

The console's structured control-plane facts moved from JSON/JSONL files into one SQLite WAL
database, `<home>/console.db` — **Phase 1** of
[ADR 0032](adr/0032-sqlite-wal-control-plane-store.md). **Shipped 2026-12-21:**

- **`console.db` (SQLite WAL, `0600`)** holds `launches` (exact `record_json` + indexed
  `ts`/`session`/`request_id`; append-only triggers), `console_audit` (append-only),
  `file_sessions`/`sources`/`artifacts` (file-facts metadata, transactionally replaced) and
  `meta`; Phase 1 schema `user_version = 1` (P1a below migrates to v2: `human_files` and
  `artifacts.from = 'declared'`); `journal_mode=WAL` verified (no fallback),
  `synchronous=FULL`, `foreign_keys=ON`, `busy_timeout=5000`, `wal_autocheckpoint=1000`.
  `request_id` is not unique (stop copies repeat it; replay uses the newest row).
- **New sixth console package `console/db`** (eighteen tracked interfaces): calls SQLite
  through `moonbit-community/sqlite3@0.2.5` (Apache-2.0; SQLite 3.49.1; native+wasm; transitive
  `moonbitlang/async`, declared 0.22.7 and resolved 0.22.11), statically linked; it owns the
  schema, migrations and the one-time legacy importer. `console/db` has no C files or
  hand-written SQLite bindings; `ffi.mbt` remains a thin helper over `@sqlite3` with only libc
  `chmod`/`rename` externs. `console/launcher` and `console/core` call it; `console/server`
  writes no files (its `/api/projects` handlers write project rows through `console/db`);
  `scripts/check-console-security.sh` allow-lists `console/db` for the `.imported` renames and
  there is no vendored C source to exclude. (The first build used an in-repo SQLite 3.55.0
  amalgamation, `native.c` and `LICENSE.sqlite`; they were removed and replaced by this
  community client before release — ADR 0032 update.)
- **Legacy import:** first open imports `launches.jsonl`, `console-audit.jsonl` and
  `files/<session>/{sources,artifacts}.json` in one `BEGIN IMMEDIATE` transaction (torn or
  malformed entries skipped), sets `legacy_imported`, and renames consumed files
  `<name>.imported` best-effort (warning only). New sessions do not write those files. There
  is no automatic downgrade; rollback is manual (restore a backup / rename `.imported` files
  back with the console stopped).
- **Kubernetes and WAL:** `console.db` (+ `-wal`/`-shm`) lives on the console's own
  `limes-console-state` PVC, not on the shared session-records claim; WAL needs a local POSIX
  filesystem, so the DB is not on NFS/SMB/RWX and K8s stays single-node in Phase 1. On
  Windows/Kiri the state root must be a WSL ext4/Kiri volume, not a Windows DrvFs mount.
  The console remains one replica.
- **What stays files:** artifact snapshot blobs, upload staging, the seed, ephemeral/diff,
  session records (`sessions/<id>/`), the gateway usage ledger (`audit/usage.jsonl`),
  transcripts, the human channel (inbox + P1a `files/`), the MCP registry + catalog,
  config/keys and tool artifacts.
- **Evidence:** `console/db` tests (schema/triggers/WAL/APIs/legacy import), caller and server
  tests, candidate-recorded goldens re-recorded for the DB-backed store and `console.db` error
  text (still 43 cases), the
  container smoke's DB assertions (0600, WAL, rows, no legacy JSON, snapshots stay files), the
  static `just moon-console-musl` link, and deploy parity; no live Docker/K8s DB run is
  recorded from this tree yet.

**What remains:** **Phase 2** — per-session `session.db` and gateway `usage.db`, with their
import/migration from the session files and usage ledger. **Phase 3** — Postgres (or another
server DB) for multi-node/HA, backups/failover and the shared-store seam; K8s stays
local-first, single-node until then. Both are trigger-based, not scheduled (see
[What is next](#what-is-next)). Also open: Windows/Kiri WAL beyond WSL ext4, and
first-party DB inspect/backup/prune tooling; a `console.db` on NFS/RWX or one physical DB for
all trust domains stays rejected.

## Human files, declared artifacts, and schema v2: P1a (2026-12-21)

The first P1 increment shipped on 2026-12-21 alongside `console.db` schema v2 (ADR 0031 P1a
update; ADR 0032 schema v2 update). It adds two things and changes no imports, gateway,
toolhost or sources rules:

- **Human files on `/human/files`.** In a **running** session, a person can attach files from
  the message composer (**Attach file**): two-step staging upload, then `POST
  /api/sessions/{id}/human-files`, listed by `GET /api/sessions/{id}/human-files`. Bytes live on
  the human channel at `<home>/human/<session>/files/<relpath>` (host-owned; read-only at
  `/human/files/<relpath>` in the agent; K8s human claim `limes-human-channels`), metadata rows
  in `console.db` (`human_files`, schema v2). They are **not sources**: no seed copy, no
  `sources` row, no restart, no workspace change, and **no auto message** — the UI shows the
  agent path and the person tells the model. Limits are shared with sources (per file
  `LIMES_MAX_UPLOAD_BYTES`, count `LIMES_MAX_SOURCES`, total
  `LIMES_MAX_SESSION_SOURCE_BYTES`, no new env var). Same name → 409, no overwrite; no delete in
  P1a; they persist across `down`/`DELETE`, and retention still prunes only `ephemeral/`. Audit
  action `human_file` is the seventh console action. Only a shell session can read the path
  (the five imports have no file read); a tool-first session cannot.
- **Model-declared artifacts via `outputs/artifacts.json`.** The optional `record_artifact` is
  realized as a model-written manifest in the workspace copy, not an MCP tool or a new binary
  (the toolhost has no workspace mount). Format:
  `{"version":1,"artifacts":[{"path":"outputs/report.md","title":"Final report"}]}`; paths may
  be under `outputs/` or elsewhere in the workspace. Declared paths under `outputs/` replace
  the convention `from: "outputs"` row (declared title wins); elsewhere they are additional
  `from: "declared"` snapshots; same-sha reuse keeps the id, a changed sha replaces it, and
  paths no longer declared/output are kept as history. Malformed/missing/non-regular/symlink/
  outside/duplicate entries and the manifest itself are skipped tolerantly; the manifest is
  capped at 256 KiB and declared entries at `LIMES_MAX_ARTIFACTS`; a declared file over
  `LIMES_MAX_ARTIFACT_BYTES` fails with the `too_large: artifact "<path>" …` message. Snapshot
  bytes stay under `files/<session>/artifacts/`; the manifest is model-authored input and the
  snapshot rows/bytes remain host-owned facts. `outputs/` and pin still work without it.
- **Schema v2.** `console.db` gains `human_files` and widens `artifacts.from` to
  `outputs|pinned|declared` via a v1→v2 migration that preserves rows; a fresh DB ends at v2; an
  older console refuses v2; the legacy importer is unchanged. Backups now include the human
  channel (`human/`, or the K8s human claim) alongside `console.db`, `files/`, `workspaces/`
  and `sessions/`.
- **Evidence.** `console/db`, launcher and server tests cover the migration, human-file
  attach/list/limits/audit and manifest snapshot semantics; UI wire tests cover the composer
  attach flow, `/human/files` list and declared label/title; the 43-case golden harness stays
  43 cases; the container smoke's files phase attaches a human file and asserts the mock agent
  reads it and declares `outputs/report.md` (`from: "declared"`), plus `human_file` audit and
  persistence. K8s/deploy tests stay 110 (human claim/Console PVC already cover it). No live
  Docker/Podman/Kubernetes run is recorded from this tree yet.
- **Still pending after P1a:** P1b shipped in the next section and P2 (the host bridge) shipped
  in v0.20.0; the MCP `record_artifact` call form and a workspace-files capability remain
  future, as do P3 connectors, and Phase 2 `session.db`/`usage.db` and Phase 3 Postgres
  (below).

## Git sources, Projects, patch export and push: P1b (2026-12-21)

**P1b** — the last ADR 0031 phase — shipped the same day alongside `console.db` schema v3
(ADR 0031 P1b update; ADR 0032 schema v3 update). It adds repository sources, Projects, patch
export and person-initiated push, and keeps the five imports, host/WIT, gateway and toolhost
unchanged.

- **Git source (repo mode).** `POST /api/sessions` accepts one
  `sources:[{kind:"git", url, ref?}]` (or `project_id`); one source mode per session — uploads,
  one repository, or one project; mixed upload+repo or project+sources is 400. A repo/project
  session is still a shell session (`allow_shell: true`, explicit **Run commands** consent),
  needs the files capability and, on K8s, the shared claim. The repository is cloned at the
  seed root `<home>/workspaces/<session>/` (including `.git`, copied to the work copy and
  excluded from `workspace.diff`); the DB stores one Git row (`url`, `ref?`, resolved 40-hex
  `commit`, `path=""`, `bytes=0`, `sha256=""`) and `file_sessions.mode="repo"`. `git` is in the
  **console image** as a control-plane dependency (not an agent/Wasm tool). URLs are
  `https`/`http`/`file` only (no SSH, no credentials in the URL); refs are branch/tag (shallow
  `--depth 1`) or 7–40 hex commit (full clone + detached checkout); clone timeout 120 s; the
  whole seed including `.git` is capped by `LIMES_MAX_SESSION_SOURCE_BYTES` (128 MiB). The
  **token** is console-side only: `LIMES_GIT_TOKEN` → `LIMES_GIT_TOKEN_FILE` → sibling
  `git.token` of `LIMES_PROVIDER_KEY_FILE` (config-dir `/config/git.token`, `0600`) →
  anonymous; `LIMES_GIT_USERNAME` defaults to `x-access-token`; token only in the `git` child
  env, never argv/logs/DB/sources/launch records/gateway/agent env, errors redacted, and
  `LIMES_GIT_TOKEN[_FILE]` filtered from session children. `GET …/sources/{sid}/content` for a
  Git source is 400 (it is the workspace, not a downloadable file).
- **Projects.** Persistent `{id, name, repo_url, ref?, instructions}` rows in `console.db`
  (`projects`, `prj_<24 hex>`), managed via `/api/projects` (the Projects view lists, creates,
  deletes and uses them; no edit form in the UI); a session
  created with `project_id` clones the project's repo/ref into its own seed and records
  `project_id` in the launch record (not a DB FK). Non-empty instructions are written verbatim
  to `<home>/human/<session>/project.md` (`0644`/`0755`, read-only `/human/project.md`; on K8s
  the Pod sees it only when the human claim is shared — the session still starts without it):
  operator-authored environment input, not prompt-injected. There is no live/shared checkout;
  deleting a project removes only the project row and leaves existing sessions, seeds,
  `project.md` and remote branches untouched. No source/repo mixes with a project.
- **Export and push.** `GET/HEAD /api/sessions/{id}/export/patch` returns `workspace.diff` as
  `limes-<id>.patch` (`text/plain; charset=utf-8`, attachment, `nosniff`; **404 only before the
  host has written `workspace.diff`**, e.g. still running/no record; a finished session with
  no changes has an empty `workspace.diff`, so `/diff` and `/export/patch` both return **200
  with an empty body**/empty attachment; unaudited): the patch is the workspace diff, not
  `git format-patch`; a zip bundle is future. `POST /api/sessions/{id}/push {branch?}` is a
  **person action** on a finished repo session: stage all changes in
  `ephemeral/<session>/work`, commit if staged (author `Limes <agent@localhost>`, message
  `limes: session <id>`), and push `HEAD:refs/heads/<branch>` to the source remote **without
  force** (default branch `limes/<session>`; timeout 120 s; same token/env/redaction). 409 for
  no Git source, running, missing work copy, no changes beyond the base commit (no remote
  branch is created), or remote failure; 400 for bad body/branch; `git_push` is the audit
  action. The seed, diff and source row are unchanged. No PR creation/`gh`, force push, SSH,
  GitHub App auth or model-initiated push.
- **Schema v3 and audit.** `sources` gains nullable `url`/`ref`/`commit`; `file_sessions` is
  rebuilt for `mode='repo'`; `projects` is created; v2→v3 migration preserves rows, a fresh DB
  ends at v3, an older console refuses v3, and the importer is unchanged. `console_audit` now
  has eleven actions (adds `git_push`, `project_create`, `project_update`, `project_delete`).
  Backups include `projects`/Git source rows (DB), repo seeds (`workspaces/`), `project.md`
  (human channel), snapshots and session records; a pushed branch lives in the remote and
  `git.token` is a separate secret.
- **Evidence.** `console/db`, launcher, server and UI tests cover schema v3/Projects, token
  resolution/redaction, URL/ref/branch validation, clone/push, project materialization/
  `project.md`, `/api/projects`, `/export/patch`, `/push`, the eleven audit actions and the
  New-form/Projects/git-source/patch/push UI flows. The 43-case golden harness stays 43 cases
  (`project_id` is omitted when absent, so existing transcripts stay identical). The container
  smoke creates a bare repo fixture, runs a repo session, exports and pushes a branch, creates
  a project session with `project.md`, and asserts DB v3, audit rows and persistence after
  `down`; `git` is in the console image. No live Docker/Podman/Kubernetes run is recorded from
  this tree yet.
- **After P1b:** P2 host bridge shipped in v0.20.0 (see
  [the P2 section](#v0200--local-host-bridge-p2)); P3 connectors remain; PR creation/`gh`, SSH
  remotes, force push, a zip artifact bundle, live/shared project checkouts, multi-repo
  sessions, GitHub App auth and a tool-first workspace-files capability. Phase 2
  `session.db`/`usage.db` and Phase 3 Postgres remain trigger-based, below
  ([What is next](#what-is-next)).

## v0.18.0 — session file I/O, the SQLite control plane, and Git/Projects

The 2026-12-21 release closes the session-file and control-plane work and adds Git and
Projects to the console. Full notes, upgrade steps and verification are in the
[release notes](releases/v0.18.0.md); the feature sections above carry the detail.

- **Session file I/O (P0/P0.1/P1a/P1b).** Uploads, one Git repository or one Project become a
  read-only seed; the agent works in a throwaway copy and the host writes `workspace.diff`;
  `outputs/` is snapshotted lazily and files can be pinned; deliverables can be declared in
  `outputs/artifacts.json`; human files attach to a running session at `/human/files/…`; patch
  export is `limes-<id>.patch` (404 only before the diff is written; a finished no-change
  session returns an empty 200 body); a person can push a branch (default `limes/<session>`,
  no force; 409 `no changes to push` creates no branch). The five imports, host/WIT, gateway
  and agent images are unchanged. See [sources, workspace, artifacts](#session-file-io-sources-workspace-artifacts-2026-12-21),
  [P1a](#human-files-declared-artifacts-and-schema-v2-p1a-2026-12-21) and
  [P1b](#git-sources-projects-patch-export-and-push-p1b-2026-12-21).
- **SQLite control plane Phase 1 (`console.db`, schema v3 at v0.18.0; schema v4 adds the tool tables — see [What is next](#what-is-next)).** Launches, `request_id`
  idempotency, the audit trail (eleven actions), file facts, `human_files`, `artifacts`,
  `projects` and Git source rows live in one WAL database on the console's own state root; the
  legacy JSONL/JSON files import once and are renamed `.imported`. The client is
  `moonbit-community/sqlite3@0.2.5` (SQLite 3.49.1, native+wasm, Apache-2.0; the earlier
  in-repo 3.55.0 amalgamation was replaced before release). Phase 2 (`session.db`, `usage.db`)
  and Phase 3 (Postgres) remain **trigger-based**, not scheduled. See
  [the Phase 1 section](#sqlite-wal-control-plane-store-phase-1-consoledb-2026-12-21) and
  [ADR 0032](adr/0032-sqlite-wal-control-plane-store.md).
- **Deployment and verification.** The console image carries `git` (control-plane only), the
  local bootstrap reads `/config/git.token`, K8s uses the shared claim for file/repo/Project
  seeds and the human claim for human files/messages (with `project.md` visible only when the
  human claim is shared; no separate human-claim 501). The 43-case golden harness is unchanged; the
  container smoke proves the files, human-file, declared-artifact and repo/patch/push/Project
  paths. Counts and evidence are in the [release notes](releases/v0.18.0.md#verification).

## v0.19.0 — model-proposed tool sedimentation (Phase 1)

The 2026-12-22 release adds the **model-proposed tool path**: a model can explicitly propose a
tool artifact it built and tested, the console validates it, and the operator grants or denies
capabilities. Full notes, upgrade steps and verification are in the
[release notes](releases/v0.19.0.md); operator detail is in
[mcp.md](mcp.md#model-proposed-tools-adr-0033-phase-1),
[local-first](local-first.md#tools-wasm-tool-artifacts) and
[operations](operations.md#the-wasm-tool-loop-build-serve-register-call); the decision is
[ADR 0033](adr/0033-model-proposed-tool-sedimentation.md).

- **Model proposes; environment validates.** `tool.propose` is an MCP tool on the
  console-synthesized `limes_control` server, reached via `limes-mcp → gateway → console`
  (`POST /mcp`, internal bearer + `x-limes-session-id`; JSON-RPC). It is not a sixth import,
  not an automatic capture and not a `reusable` flag. The console validates the manifest,
  digest, sizes (256 KiB manifest / 32 MiB Wasm), path/symlinks and the full permission
  grammar, and stores host-owned candidates under `<home>/tools/candidates/`; quotas are 200
  live and 64 pending.
- **Capability grants are the operator's action.** Empty-permission pure-compute tools
  auto-activate (`session` scope by default; `LIMES_TOOL_AUTO_GLOBAL=1` allows `shared`);
  anything requesting a capability or using an unknown permission key stays pending until the
  operator grants the requested set in full via `GET,HEAD /api/tool-proposals` and
  `POST /api/tool-proposals/{id}/grant|reject|revoke` (all 200 `{"tool":view}`). The model
  cannot self-grant, widen scope, choose a session, edit rows or the registry. The operator's
  action is a capability/safety decision, not a judgment on whether the abstraction is worth
  keeping.
- **Serving once, without a DB in the toolhost.** The operator pre-provisions
  `limes-toolhost serve --tools-dir <home>/tools/active` once; it serves each active tool at
  `/mcp/<name>` (unknown 404; wrong `params.name` JSON-RPC `-32602`; `POST /mcp` serves all
  valid tools for debug/compat) and hot-reloads, with no DB, compiler or key. The console
  materializes atomic active directories and removes them on revoke; `LIMES_TOOLHOST_URL`
  makes active tools catalog servers `limes_tool_<name>` (`served:false` and not callable
  without it). The manual `limes-toolhost register`/manifest path and external MCP servers are
  unchanged.
- **Catalog and DB v4.** Per-session catalogs are `<home>/mcp/catalogs/<session>.json` (global
  `mcp/catalog.json` stays the default), rewritten at startup, session create, every control
  change, and lease/policy; the agent's `LIMES_MCP_CATALOG` points at its own file.
  `console.db` gains **schema v4**: `tools`, `tool_builds`, `capability_grants` and append-only
  `control_events` (six actions, separate from the eleven `console_audit` actions); v3→v4
  migrates on open preserving rows, and an older console refuses v4. The console is the only
  DB writer; the gateway adds `x-limes-session-id` only for the `limes_control` lease, and
  `GET /api/tools` remains the operator-registry artifact view.
- **Deployment and verification.** Local: toolhost on `limes-console-net` with the active dir
  mounted read-only and `--tools-dir`; K8s: optional
  [`deploy/toolhost-k8s.example.yaml`](../deploy/toolhost-k8s.example.yaml) mounting the console
  state PVC read-only (single-node Phase 1); `start` forwards `LIMES_TOOLHOST_URL`,
  `LIMES_TOOL_AUTO_GLOBAL` and `LIMES_TOOL_PROPOSALS` (the Windows `up` gap is documented).
  The measured totals, the console/UI breakdown and the tool-loop/deploy evidence are in the
  [release notes](releases/v0.19.0.md#verification); README and
  [verification](verification.md) publish the aggregate counts.

## v0.19.1 — tool approvals UI

The 2026-12-22 follow-up adds the operator **Proposals** view to the console UI for the Phase 1
model-proposed tool path shipped in v0.19.0. It is UI-only: no schema, API, backend, env or
toolhost change, and `console.db` stays at schema v4. Full notes, upgrade steps and verification
are in the [release notes](releases/v0.19.1.md); the operator detail is in
[mcp.md](mcp.md#model-proposed-tools-adr-0033-phase-1),
[local-first](local-first.md#tools-wasm-tool-artifacts) and [ui/README.md](../ui/README.md);
the ADR update is in [ADR 0033](adr/0033-model-proposed-tool-sedimentation.md).

- **Separate operation view.** Sidebar **Proposals** (`#proposals-toggle`, after
  Tools/Projects) opens `#proposals-view` ("Tool proposals"), separate from the read-only
  **Tools artifacts** panel (`#tools-view` / `GET /api/tools`, unchanged). It fetches
  `/api/tool-proposals` lazily on open/refresh, closes Tools/Files/Projects when opened (and is
  closed by them or by selecting a session), and does nothing on open; no proposals polling, no
  auto-grant.
- **Facts, then capability actions.** Cards show name/version, status, proposing session,
  requested capabilities (`none (pure compute)` under the full grammar), validation presence,
  created/activated/revoked times, and active **Served** / **Not served** facts. Pending cards
  offer a scoped **Grant capabilities** (`session` default; `shared` allowed) or **Reject**
  (optional reason); active cards offer **Revoke**; rejected/revoked cards are read-only. Errors
  keep the card/scope/reason and show the API sentence, a 401 returns to the token form,
  in-flight actions disable controls, and drafts survive refresh/reloads.
- **Freehand unchanged.** The view is operator-only, shows facts, and offers only
  grant/reject/revoke; the hint states the operator grants capabilities and safety, not whether
  the abstraction is worth keeping. No ranking, recommendation, quality score, auto-grant,
  edit form, bulk approval or auto-selected/injected tool.
- **Verification.** The shell-check total was unchanged from the previous release; 252 Rust
  tests and a MoonBit test total of **651** (including **62** UI js tests and **862** wire
  assertions), golden 43, ADRs 33; the existing 714 UI assertions remain green and
  `build/ui/app.js` builds at 991,433 B. The
  console 411 breakdown and tool-loop/deploy evidence are in the
  [release notes](releases/v0.19.1.md#verification).

## v0.19.2 — frontend: Luna CSS Style API pilot and static styles

The 2026-12-22 follow-up is a **UI-only styling refactor** with no behaviour, API, backend, DB,
env, DOM id, marker class, copy or policy change (`console.db` stays schema v4). Full notes,
upgrade steps and verification are in the [release notes](releases/v0.19.2.md); the UI
implementation is in [ui/README.md](../ui/README.md) and the CSS architecture in
[development](development.md#ui-and-css-development).

- **Luna CSS Style API pilot for Proposals.** `ui/src/styles.mbt` declares 33 top-level
  immutable `@css.Style` values; `ui/src/proposals.mbt` keeps every existing marker class and
  appends generated atomic classes, with dynamic variants via `.when`. One deterministic
  sheet (`luna_css()` = `@css.stylesheet(luna_styles())`) is injected once at startup as
  `<style id="luna-css">`; `ui/src/moon.pkg` imports `mizchi/luna/x/css`.
- **Static legacy CSS.** The hand-written Proposals block and responsive rules were removed
  from `ui/site/index.html`; the 106 file/Projects/human/git rules formerly returned by
  `files_css()` moved verbatim into the page shell as one static block; `files_css()`,
  `install_files_styles()` and `<style id="files-styles">` were deleted. All legacy CSS is
  static from first paint; no runtime-injected legacy styles remain.
- **Tradeoffs, measured.** `build/ui/app.js` 991,433 → **1,109,975 B** (+118,542 B);
  `build/ui/index.html` 17,456 → **23,201 B** (+5,745 B: −3,700 proposal block, +9,315 moved
  CSS); generated `#luna-css` **2,665 B** (90 atomic rules + 5 media blocks). A local
  `luna css compile` experiment (Node 24 CLI + static `luna.css`) reached ~1,065,262 B,
  recovering only ~45 KB, and was deliberately not adopted.
- **Freehand unchanged.** Style-only: facts, actions, copy, operator-only scope and the
  no-ranking/no-auto-grant/no-auto-selection boundary are untouched; no new data, capability,
  policy or model-visible change.
- **Verification.** The shell-check total was unchanged from the previous release; 252 Rust
  tests and a MoonBit test total of **656** (including **67** UI js tests and **910** wire
  assertions; +5 styles tests / +48 CSS assertions, existing 862 green), golden 43, ADRs 33,
  tool-loop suite 289, deploy suite 120; backend/DB/API unchanged. Full detail is in the
  [release notes](releases/v0.19.2.md#verification).

**Future, non-blocking frontend follow-ups:** migrate the remaining views (Tools/Files/
Projects/page shell) to the Luna Style API; optionally static-compile/precompile the sheet
when Node 24 is available in the build/CI; JS minification/code-splitting; and a real-browser
(Playwright) visual pass. None gates the current release. (The view migration was completed
in v0.19.3; see below.)

## v0.19.3 — faster CI/release + all views on Luna CSS

The 2026-12-22 follow-up has two independent tracks and changes no runtime behaviour: CI/release
wall-time optimization, and completion of the Luna CSS Style API migration started in v0.19.2.
Full notes, timings, coverage map, validation findings, upgrade and verification are in the
[release notes](releases/v0.19.3.md); the UI architecture is in
[ui/README.md](../ui/README.md#css-architecture-v0193); the CI/release maps are in
[development](development.md#ci-and-release-workflows).

- **Tags run only `release.yml`.** `ci.yml` triggers on main/PR/dispatch with parallel `test`,
  `ui`, `integration` and `packaging`; release is split into `verify`, `artifacts`,
  `integration` and `publish` (`needs` all three; nothing publishes until they pass).
  Baseline: CI `test` 1147 s (~19m07), `packaging` 428 s; release `publish` 1088 s (~18m08);
  a tag ran both CI and release. Measured on the final branch dispatch: CI `test` ~10m54, `ui`
  ~1m53, `integration` ~3m24, `packaging` ~7m17; release `verify` ~9m32, `artifacts` ~5m27,
  `integration` ~3m53, `publish` 62 s (no push); release wall ~10m34. Every check is preserved
  and redistributed; the coverage map is in the release notes and [verification](verification.md).
  Dev-only images (toolhost, code-moonbit builder), the Kiri-slim variant and `just bindings`
  remain main/PR CI checks; a tag relies on main CI at the same commit. Branch/tag-protection
  contexts change (`ci` no longer runs on tags). Validation findings: the new `publish` job
  lacked `just` (commit `38ef57e`), and the concurrency overlap test margin was widened to
  2.5 s commands / 4.5 s ceiling (commit `1dffbb3`; queued >5 s, overlapping ~3.1–3.3 s;
  property unchanged).
- **All views on the Luna CSS Style API.** `ui/site/index.html` is a **1,831 B** base/token
  layer only (11 selectors / 39 declarations; no view selector, `@media` or keyframe); every
  view is declared in `styles.mbt` (911 lines: shared + Proposals + sheet), `shell_styles.mbt`
  (1,354 lines) and `files_styles.mbt` (1,389 lines) — **225** top-level `@css.Style` values /
  **199** class helpers, marker classes first + atoms, `.when` state variants, one generated
  `#luna-css` sheet (**8,219 B**, 276 atomic rules, 19 media blocks: 11×900px, 8×520px).
  Mapping: 271 unique old declarations / 252 rule blocks → 239 generated + 39 base (7
  overlap, 0 unaccounted); 245 old selectors mapped. `styles_migration_wbtest.mbt` (+6 tests)
  asserts the old-declaration manifest, helper→atom wiring, variants and purity; the wire
  test is 910 → **1,131** (+221; 904 old labels unchanged, 6 retargeted); js package tests
  67 → **73**. `build/ui/app.js` 1,109,975 → **1,248,737 B** (+138,762 B; +257,304 B vs
  v0.19.1); `index.html` 23,201 → 1,831 B. Future work: optional static compile/precompile
  (Node 24), JS minification/code-splitting, Playwright, further style-runtime trimming.
- **Freehand unchanged.** Style-only UI refactor and build/publish plumbing: no new
  capability, data, policy, route, env or DB change; Proposals remains facts plus
  grant/reject/revoke; no model-visible change.
- **Verification.** The shell-check total was unchanged from the previous release; 252 Rust
  tests, a MoonBit test total of **662** (wasm 116, js 73, native 473), UI 73 js tests /
  1,131 wire assertions, golden 43, ADRs 33, tool-loop 289, deploy 120; backend/DB/API
  unchanged (schema v4). Branch dispatch measured; the final main/tag run gates the release.
  Full detail is in the [release notes](releases/v0.19.3.md#verification).

**Future, non-blocking UI/CI follow-ups:** optional static compile/precompile (Node 24), JS
minification/code-splitting, Playwright visual pass and further style-runtime trimming; update
branch/tag protection or ruleset required checks for the new job names and optionally tune
caches further. None gates the current release.

## v0.20.0 — local host bridge (P2)

The 2026-12-22 release ships **P2** of [ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md),
built on **v0.19.3** (its tags-run-only-`release.yml` CI/release map and all-Luna CSS
architecture carry forward): the **local-only host bridge** for **Open a folder…** and
**Save to folder…**, with the implementation contract in
[ADR 0034](adr/0034-local-host-bridge.md). Full notes, upgrade steps and verification are in
the [release notes](releases/v0.20.0.md); the operator guide is
[local-first](local-first.md#the-local-host-bridge-p2-open-a-folder--save-to-folder), the
service view is [operations](operations.md#local-host-bridge), and the UI is in
[ui/README.md](../ui/README.md). It is local to the host entries and **does not change the
session contract**: `console.db` stays schema v4, the eleven audit actions stay, the golden
harness stays 43 cases, and K8s/remote consoles keep `host_bridge: null`.

- **Loopback bridge in the host entries.** Linux `limes-console` gains `bridge` and
  `start`/`down` lifecycle; Windows `tools/limes-launcher` gains a detached bridge child
  (`bridge` command, standard-library Node) because `up` returns after health. Both bind
  `127.0.0.1:<ephemeral>` with a fresh 64-hex token, per-start state file
  `<home>/host-bridge.json` (`0600`, `{pid,url,origins,started_at}`, never the token) and
  CORS/Origin/Host/Bearer checks. `start`/`up` pass `LIMES_HOST_BRIDGE_URL`/`_TOKEN` to the
  console container only when the bridge came up; `GET /api/host` returns
  `host_bridge: {"url","token"} | null`, and `/api/health`, logs, DB and audit never carry it.
  A failed bridge only warns; `down` stops it even when the console container is absent.
- **Native picker, opaque grants, no browser path.** `POST /grants` opens a host-owned picker
  (Linux `zenity`/`kdialog` or `--picker`/`LIMES_HOST_BRIDGE_PICKER`; Windows PowerShell
  `FolderBrowserDialog`); a `path`/`root` field is refused, cancel is a no-op, no picker is
  `503`, and grants are in-memory (max 64, oldest evicted; a restart drops them). The browser
  only gets an opaque grant, a display name and a summary — never an absolute path.
- **Open a folder…** — deterministic walk with the VCS/build and secret skip rules (always
  skipped, no override; symlinks/non-regular/unreadable listed and never followed), limits
  (`LIMES_HOST_BRIDGE_MAX_FILES` 200 / `_MAX_BYTES` 128 MiB / `_MAX_FILE_BYTES` 32 MiB; `413`
  before a grant), SHA-256 manifest, summary + skipped list, explicit **Snapshot N files**
  confirm, then per-file staging through the existing `POST /api/uploads`/`PUT …/content`
  path under relative names. Run-commands consent, Create, limits and rollback are unchanged.
  Reads re-verify size/SHA-256 and return `409` if a file changed since the snapshot.
- **Save to folder…** — artifacts (default checked) and changed workspace files (default
  unchecked) → picker destination → bridge `plan` (overwrites / changed-since-snapshot /
  `requires_confirmation`) → explicit **Overwrite and save** when needed → atomic temp+fsync+
  rename writes with relative paths preserved. Destination files are never auto-overwritten;
  symlink/parent/traversal checks apply; export does not apply snapshot skip rules; a `409`
  re-plans instead of retrying blindly. Artifact bytes are fetched through the existing
  audited download route; bridge writes are not console audit rows.
- **P2 panels on the v0.19.3 Luna CSS architecture.** The Open a folder and Save to folder
  panels are declared through the **Luna CSS Style API** in `ui/src/bridge_styles.mbt`
  (24 `@css.Style` values / 27 class helpers, included in `bridge_styles()`/`luna_styles()`);
  `ui/site/index.html` stays the 1,831 B base/token layer only and one generated `#luna-css`
  sheet covers every view, including the P2 `.save-check` selected variant and 520px rules.
- **Freehand unchanged.** The bridge adds no model tool, prompt, policy or auto-curation; the
  person's picker choice is the only authority, folder paths/skipped secrets/destination names
  never reach the model, and the model sees the same workspace/artifacts/diff. No host mounts,
  no live sync, no secret-include override, no arbitrary path, no Git via bridge, no zip, no
  Windows CI picker test and no persisted folder path. See
  [limitations](limitations.md#local-host-bridge-p2).
- **Verification.** Coverage is at four layers — `console/src` bridge/picker/walk/grant/start/
  down tests (72→89), `console/core`+`console/server` `/api/host` tests (60→67, 66→67), Node
  `bridge.test.mjs` + launcher tests (**114** tests, 114 pass), `tests/host_bridge_tests.sh`
  (`just bridge-test`, **382** host-bridge assertions, in `just check`, so CI `test` + release
  `verify`), the container smoke's `host_bridge` lifecycle assertions (CI `packaging` +
  release `publish`), and the UI js/wire Open a folder / Save to folder flows.
  **1825** shell checks (v0.19.3's 1441 + 382 bridge-test + 2 deploy; deploy 122, tool-loop
  289), **252** Rust tests (unchanged), **698** MoonBit tests (wasm 116 / js **84** / native
  **498**; v0.19.3: 662 = 116/73/473; console total **436**), UI **84** js tests / **1,297**
  wire assertions (was v0.19.3's **73** / **1,131**; +11 / +166, existing 1,131 green),
  `build/ui/app.js` **1,423,796 B** (+175,059 B; `index.html` stays 1,831 B), golden **43/43**
  unchanged, **34** ADRs. Full detail is in the
  [release notes](releases/v0.20.0.md#verification) and
  [verification](verification.md#the-local-host-bridge-p2).

## What is next

The **P2 local host bridge shipped** on 2026-12-22 (v0.20.0; see
[v0.20.0](#v0200--local-host-bridge-p2)), completing the ADR 0031 file story for local
folders. The **model-proposed tool sedimentation Phase 1 shipped** on 2026-12-22 (v0.19.0,
item 1; see [v0.19.0](#v0190--model-proposed-tool-sedimentation-phase-1)), with the operator
**Proposals** UI following in v0.19.1 (see
[v0.19.1](#v0191--tool-approvals-ui)), the frontend styling pilot (Luna CSS Style API,
static page CSS) in v0.19.2 (see
[v0.19.2](#v0192--frontend-luna-css-style-api-pilot-and-static-styles)), the completion of
that migration plus the CI/release restructuring in v0.19.3 (see
[v0.19.3](#v0193--faster-cirelease--all-views-on-luna-css)) and the **P2 local host bridge**
in v0.20.0 (see [v0.20.0](#v0200--local-host-bridge-p2)); the **session file
I/O P0/P0.1/P1a/P1b/P2** and the
**control-plane SQLite store Phase 1** shipped on 2026-12-21/22 (v0.18.0 and v0.20.0, items
10 and 11); and the **Wasm tools closed loop shipped its M1** on 2026-12-20 (item 1). The
**confirmed re-prioritization after v0.19.0/v0.19.1/v0.19.2/v0.19.3/v0.20.0** is:

- **Next main track — security and evidence.** With the local file story complete through
  P2, the next main track is the security/evidence stack: egress control (item 6),
  tamper-evident evidence (item 5), a gateway spend ceiling (item 3) and short-lived
  credentials (item 4). They are the precondition for letting capabilities — including
  proposed tools — grow. Playwright (item 8), Windows/Kiri parity and a first-party DB
  inspect/backup/prune CLI are smaller items tracked beside them.
- **Then — P3 connectors and object storage.** Connectors and object storage follow the
  security/evidence track; the workspace-files/executor contract comes later still.
- **Frontend follow-ups — future, non-blocking.** All views are migrated to the Luna CSS
  Style API (pilot in v0.19.2, the remaining views and the P2 panels in v0.19.3/v0.20.0).
  What remains is optional: static compile/precompile (Node 24), JS minification/
  code-splitting, the Playwright visual pass (item 8) and further style-runtime trimming.
  These are follow-ups, not prerequisites for the security/evidence track.
- **CI/release follow-ups — future, non-blocking.** Update branch/tag protection or ruleset
  required checks for the v0.19.3 job names (`ci` no longer runs on tags); further cache
  tuning and wall-time work are optional. The dev-only images (toolhost, code-moonbit
  builder), the Kiri-slim variant and `just bindings` remain main/PR CI checks; a tag relies
  on main CI at the same commit for them.
- **Tool plane Phase 2 — future, not the next track.** The approval UI shipped in v0.19.1;
  remaining follow-ons after Phase 1: capability grammar v2 with partial grants/effective
  manifests, workspace tools or a session executor, `value_ref`/secret broker, version
  upgrade/rollback beyond one row per `(name, version)` and one live name, bulk approval and
  multi-node/HA. Phase 1 deliberately excludes these; see the
  [v0.19.1 release notes](releases/v0.19.1.md#not-in-this-release). The manual
  `register`/manifest path and external MCP servers stay unchanged.
- **SQLite Phase 2/3 are trigger-based, not scheduled.** They start only when a concrete
  trigger appears: a cross-session evidence/audit query that single-writer `console.db` should
  not carry, a multi-writer/multi-replica need, a tamper-evidence requirement files cannot
  meet, or an HA requirement. Until then `console.db` stays the single-node local WAL store;
  there is no DB service in the local-first path.
- **Deferred, not in the next track:** PR creation/`gh`, SSH remotes, force push, a zip
  bundle, live project checkouts, multi-repository sessions, P3 connectors/object storage,
  automatic tool deactivation, tools baked into the image, OCI signing/marketplace and
  per-session toolhost sidecars.

**P2 is no longer pending.** The host bridge, the local folder snapshot/save flows and their
lifecycle shipped in v0.20.0; the remaining P2 non-goals (no live sync/mounts, no arbitrary
path, no bridge in K8s/remote, no Git via bridge, no secret include override, no zip, no model
folder access, no Windows CI picker test, no folder-path persistence) are deliberate limits,
not deferred work. The **session file I/O** item is now complete through P2; P3 connectors and
object storage are the next file-related work after security/evidence.

The **local sandbox** (item 2) remains the active runtime track, and the security stack of
[ADR 0005](adr/0005-security-posture.md) (items 3–6) is the next main track. In-house Wasm workloads
are deferred for a mature open-source runtime
([ADR 0028](adr/0028-wasm-workloads-deferred-adopt-oss.md)), and real OpenSandbox integration
is deferred ([ADR 0009](adr/0009-execution-sandbox-split.md) update); both are listed under
[Deferred, adopt later](#deferred-adopt-later). A typed `tools` sixth import is **not**
deferred — it was rejected ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md))
and is listed under [Deliberately not built](#deliberately-not-built).

1. **The Wasm tools closed loop — build, serve, register, reuse (M1 shipped 2026-12-20; model-proposed path Phase 1 shipped 2026-12-22 in v0.19.0).**
   The tool plane (`limes-forge` → `limes-toolhost` → gateway → console registry/`GET /api/tools`
   → `limes-mcp`; [ADR 0017](adr/0017-tool-artifacts-and-toolhost.md),
   [ADR 0018](adr/0018-toolhost-lifecycle.md)) is now a loop a model and an operator can
   actually walk: [ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md) and
   [mcp.md](mcp.md#the-tool-loop-closed) have the per-step detail. **Shipped in M1:**
   - **build path**: the `limes:code-moonbit` image carries `limes-forge`, `limes-toolhost` and
     the MoonBit toolchain; `forge` (`LIMES_ALLOW_FORGE` / console `allow_forge`) is enforced
     best-effort for direct `limes-forge` commands, with the image as the real gate;
   - **serve**: `limes-toolhost:dev` service image (static toolhost + `moonrun`, no compiler,
     no key; loopback for a host process, `0.0.0.0` inside a private Compose/session network
     reachable only from the gateway);
   - **register**: `limes-toolhost register` turns a manifest into the console registry entry
     and allowlist, digest-checked, idempotent and atomic; the console hot-reloads the registry
     on the next MCP-touching request and rewrites `<home>/mcp/catalog.json`;
   - **local MCP wiring**: the registry file and secrets mount into the console container, the
     toolhost runs on `limes-console-net`, and `LIMES_LAUNCHER_MCP_INTERNAL_URL` is
     `http://limes-console:18991`; the same env wires the catalog, gateway lease and agent env
     ([local-first](local-first.md#tools-wasm-tool-artifacts));
   - **end-to-end test + walkthrough**: `tests/tool_loop_tests.sh` in `just check` — session A
     (shell-enabled, `allow_forge`) builds and tests a tool; the operator registers and serves
     it; session B (tool-first) discovers it with `limes-mcp list` and calls it; the result
     reaches the transcript and the ledger.

   **What remains** (not missing joins): the manual publish path (`register` + registry)
   remains for external MCP servers and manually served artifacts. Model-proposed tool
   sedimentation Phase 1 (ADR 0033, shipped 2026-12-22 in v0.19.0) adds the other path:
   **proposal → validation → capability grant**. `tool.propose` is an MCP tool on
   `limes_control`, not a sixth import; pure-compute tools auto-activate in `session` scope by
   default (`LIMES_TOOL_AUTO_GLOBAL=1` allows shared), everything with capabilities is
   operator-approved via the console's **Proposals** view or `/api/tool-proposals`; the operator pre-provisions the `--tools-dir`
   toolhost once and it never reads `console.db`; the console stays the single writer of
   `console.db` schema v4. Phase 1 has no auto-capture/counter/implicit `reusable`, no automatic
   deactivation, executor routing, workspace tools or partial capability narrowing; the
   operator **Proposals** view is the UI (v0.19.1). The
   builder is `limes:code-moonbit` only; the toolhost is operator-managed and a bad registry
   edit keeps the last good state; local MCP needs the operator env and a reachable console; a
   structurally separated sandbox still needs the MCP broker; OAuth refresh and a stateful SSE
   client remain [MCP Phase 2](mcp.md#phase-2-what-is-deliberately-missing); no marketplace or
   OCI signing. **M2 — native calls — is withdrawn:** the typed `tools` sixth import was
   rejected as not a clean design, the five-import contract stays final and the constrained
   `limes-mcp` bridge stays the call path; its one-shell-round-trip and gateway-reachability
   limits are accepted ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)).
2. **Local sandbox as the default isolation story.** `LIMES_LOCAL_SANDBOX=auto` already picks
   bubblewrap when the host probes it usable and otherwise degrades, and commands already run
   in their own user/PID namespace where the host allows it; `tests/local_sandbox_tests.sh`
   covers the mount view, `share`/`isolate` network, deadline kill and `limes stop`. What is
   still open: (a) decide whether `auto` (rather than today's `none`) becomes the default once
   it is proven on the target runtimes — Docker/Kiri, where nested user namespaces and
   `--unshare-pid` proc mounts are often denied; (b) prove the bwrap + per-command namespace
   combination on a real Docker/Kiri host, not only in this dev container; (c) the limits that
   stay: no seccomp filter, no cgroup CPU/memory/PID limit, `LIMES_LOCAL_SANDBOX_NET=share`
   keeps the gateway reachable while `isolate` cuts egress and the gateway together; (d) keep
   `limes doctor` reporting what is actually in force. Egress (item 6) and these gaps are the
   work; the container remains the real boundary.
3. **What the gateway may refuse.** MCP routes now require the per-session capability token,
   but the model routes remain an unauthenticated loopback server in the agent's network
   namespace, so a command can still spend through them outside the host's tree budget (the
   ledger records it). An authenticated channel is hard when both share a uid; a
   gateway-side spend ceiling is the cheap backstop. Decide before calling the economics done.
4. **Credential issuance, as a platform capability.** Short-lived, per-repository tokens
   (GitHub App installation tokens, OIDC → STS) are what makes "no long-lived key in the
   workspace" true by construction. The runtime should not grow an issuer: it should accept what
   a platform mints. Model-provider keys cannot be made ephemeral — see ADR 0005 — which is why
   the gateway/console lease stays the answer for that one (console management landed in
   ADR 0016).
5. **A record that is evidence, not just a record.** `exec.jsonl` exists and is chained, but it
   lives where the model can write, so "who can prove what happened" still ends at the gateway.
   Making the host's record tamper-evident needs a witness outside the sandbox — a signing
   route, an append-only sink, or ADR 0004's second execution boundary.
6. **Command egress control.** The credential is out of the sandbox but the network is not, and
   `unshare -n` is denied inside the container (measured). ADR 0009 kept egress **open by
   default** and moved the question to the provider; with OpenSandbox real integration deferred,
   the same question belongs to the local sandbox work. On Kubernetes there is a cheaper first
   step: the session Pod has unrestricted egress by default and no NetworkPolicy is applied, so
   it can reach cluster services and, on a cloud, the node metadata service.
   `deploy/networkpolicy.yaml` is the opt-in first step now — a Pod-level step a person
   applies — but enforcement is the CNI's (`kind`'s default does not enforce one) and it is
   untested on a cluster that enforces one.
7. **Streaming, richer stops and a live tail — implemented (WIT 0.3.0).**
   Stage C shipped on 2026-12-20: `limes:agent@0.3.0` adds `execute-stream` over an
   `exec-event` stream (`chunk` / `finished` / `failed`), gives `execute-until` a pattern list
   and a `hang_s` silent-command window, and the guest loop reads chunks and can drop the
   stream to stop the command. The host streams across the local, mock and OpenSandbox
   backends (the OpenSandbox path stays mock-tested while its real integration is deferred); a
   streaming command's `exec.jsonl`/journal rows and `last-command.txt` are the same as before
   ([ADR 0027](adr/0027-streaming-observations-implemented.md)). The two cheap wins that did
   not need their own WIT bump landed with it: multiple host-side patterns plus hang detection,
   and a live `<session>/log/live-command.txt` that `limes watch` tails while the command runs
   (the final timeline row still repeats the output). What the capability changes is *who
   decides* mid-command (guest/harness stateful policy vs one host substring): the model still
   runs only at turn boundaries, so it receives output at the end of the turn. Still open: a
   console live view and `error-context`, which the MoonBit generator still cannot handle.
8. **A real browser in CI.** The wire test proves the DOM and the requests against jsdom; it does
   not prove rendering, layout or focus. A Playwright job is the missing half, and it belongs in
   CI because the development container has no `libglib`/`nss`.
9. **Keep the release workflow honest.** Since v0.19.3 a tag runs only `release.yml` (which
   also runs on `main` pushes for `edge` and on manual dispatch, optionally without publishing),
   and the final main/tag run gates each release — green on `v0.15.0` (musl build, `version`,
   `doctor`, an offline session, and the gateway refusing to start without a credential). The
   next tags should keep paying that cost so the path cannot rot.
10. **Session file I/O — P0/P0.1/P1a/P1b/P2 shipped; P3 connectors next.** P0 shipped 2026-12-21 (see [the history section](#session-file-io-sources-workspace-artifacts-2026-12-21)).
    **P1a** shipped the same day: mid-session human files on `/human/files` and model-declared
    artifacts via the optional `outputs/artifacts.json` manifest (the `record_artifact` path
    realized as a model-written manifest, since the toolhost has no workspace mount), with
    `console.db` schema v2 (see [the P1a section](#human-files-declared-artifacts-and-schema-v2-p1a-2026-12-21)).
    **P1b** shipped the same day: Git as a first-class source and Projects — the console image
    carries `git`, clone/push run on the console side with a console-side token, repo mode and
    Projects get their own seeds, patch export is the review unit, and a person-initiated push
    to `limes/<session>` (no force) is the export; schema v3 and eleven audit actions (see
    [the P1b section](#git-sources-projects-patch-export-and-push-p1b-2026-12-21)). PR
    creation, SSH remotes, force push, a zip bundle, live project checkout and
    multi-repository sessions remain future; an MCP `record_artifact` call form remains future.
    **P2** shipped 2026-12-22 in **v0.20.0**: the local-only loopback host bridge in the Linux
    `limes-console` and Windows `tools/limes-launcher` for native folder pick/snapshot
    ("Open a folder…") and "Save to folder…" ([ADR 0034](adr/0034-local-host-bridge.md), see
    [the P2 section](#v0200--local-host-bridge-p2) and
    [the release notes](releases/v0.20.0.md)); it is local-only, has no host mounts/live sync,
    no arbitrary path, no secret include override and no bridge in K8s/remote.
    **P3:** connectors and object storage are the next file-related work (after the
    security/evidence track). The workspace-files/executor contract (a later, operator-installed
    capability with enforced `fsRead`/`fsWrite`) comes later still. Deliberately not in those
    phases either: host mounts as the primary UX, live bidirectional sync, a sixth guest import
    — file sessions stay shell sessions until that capability lands
    ([ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md),
    [limitations](limitations.md)). (For file I/O there is still no extra package; the later
    SQLite work added `console/db` as the deliberate sixth console package — ADR 0032.)
11. **Control-plane store — Phase 2 and 3 (SQLite per domain, then Postgres), trigger-based.**
    Phase 1 shipped 2026-12-21 ([ADR 0032](adr/0032-sqlite-wal-control-plane-store.md)): `console.db` holds
    launches, `request_id` idempotency, quota/retention inputs, the console audit trail and
    file-facts metadata; schema v2 adds `human_files` and `artifacts.from = 'declared'`, schema
    v3 adds Git source columns, `mode='repo'` and `projects`, and schema v4 adds the
    tool-sedimentation tables `tools`, `tool_builds`, `capability_grants` and append-only
    `control_events` (ADR 0032 schema v2/v3/v4 updates; eleven `console_audit` actions stay
    separate from `control_events`). **Phase 2:** per-session `session.db` and gateway `usage.db` —
    migrating the session record and the hash-chained usage ledger into their own trust-domain
    databases, with import/migration and the same WAL/local-FS constraints. **Phase 3:**
    Postgres (or another server DB) for multi-node/HA Kubernetes, shared-store backups and
    failover; K8s stays local-first and single-node until then. **Both phases are trigger-based,
    not scheduled.** Phase 2 starts only when a concrete trigger appears — a cross-session
    evidence/audit query that single-writer `console.db` should not carry, a
    multi-writer/multi-replica need, or a tamper-evidence requirement files cannot meet; Phase 3
    starts only when multi-node/HA is actually required. Until a trigger lands, Phase 1's
    single-writer `console.db` stays and there is no DB service in the local-first path. Also
    open: Windows/Kiri WAL on volumes beyond WSL ext4, and a first-party DB
    inspect/backup/prune command. Deliberately not in any phase: one physical database for all
    trust domains, a WAL DB on NFS/RWX, or a DB service in the local-first path.

### Deferred, adopt later

- **Wasm workloads.** No in-house runtime ([ADR 0028](adr/0028-wasm-workloads-deferred-adopt-oss.md)):
  no `WorkloadArtifact`, `WasmSandbox`, `run_module`, module cache or `workload` variant; the
  P0–P4 design in [Wasm workloads](wasm-provider.md) is kept as the adoption checklist. When a
  concrete need appears, integrate a mature open-source runtime (wasmtime CLI/library in its
  own container, WasmEdge, WAMR, SpinKube/containerd-wasm-shims, a K8s RuntimeClass) behind
  `work`/`SandboxProvider` or as the toolhost's execution backend, keeping the invariants:
  separate WASI-only engine/linker (never the agent's five-import linker), separate
  process/container for untrusted modules, digest + preopen allowlist, fuel/epoch or an
  equivalent bound, no sixth import unless a `workload` variant on `work` is needed.
- **Real OpenSandbox integration.** The provider SPI, client, mock conformance tests and
  `deploy/opensandbox/` stay; real deployment and gates G1–G3 are deferred (ADR 0009 update).

## Loops: implemented and next

The work here is loops, not a new runtime. Whole-task delegation and four profile harnesses
are implemented as experimental, opt-in code; the selector and consensus are the next designs.

**Implemented (experimental).**

1. **Delegate the root task.** With sub-agents enabled and more than one loop offered,
   `minimal`'s prompt tells the model it may hand the whole task to another offered loop —
   spawn an agent task with the entire task as its spec, wait, and return the child's summary.
   The human's set is unchanged, the host still routes nothing, and `--allow-subagents` still
   gates the second model loop. The root stays on its launch component and its record still
   says `minimal`; the child's record carries the chosen harness. Nothing is hot-swapped.
   [ADR 0008](adr/0008-harness-selection.md) records the decision and its boundary.
2. **`code`, `verify`, `research` and `code-moonbit` profiles.** Four components over the
   same shared loop and the same five imports, no WASI, built by `just kernel`; the
   `limes:dev` image carries all four and a run names them with `LIMES_HARNESSES`. `code`
   acts by writing and running code, `verify` drafts and checks with real commands and tests,
   `research` scopes, gathers, reads and cites, and `code-moonbit` edits and checks MoonBit.
   `code` and `verify` still need a toolchain-carrying image and a writable workspace;
   `code-moonbit` has a dedicated Debian + MoonBit image (`just image-code-moonbit`) and a
   runtime check/install fallback; `research` still has no typed embedding or retrieval
   import. None has passed
   the bench gate.

**Next.**

3. **The selector.** A loop that chooses a loop when the model declines is a fallback, not the
   mechanism. It is not implemented, and it is conditional on the model declining often enough
   that a fallback pays for its own loop.
4. **Consensus.** Two loops agreeing means two model loops per turn; it is deferred until the
   single-loop arms show a gap that agreement closes, which no measurement shows today.

**The bench gate.** No new loop ships on a design argument. It enters as its own arm in
`bench/harness-arms.sh`, over the same tasks and model, and ships only if it beats `minimal` on
success, or matches it at lower cost, at the pre-registered bar for that task set; otherwise it
stays a branch and [limitations](limitations.md) says so. Having code in the tree is not
passing the gate: `code`, `verify`, `research` and `code-moonbit` remain opt-in experiments until their arms
run, and the selector is conditional on the same measurement.

## Deliberately not built

- **A typed `tools` sixth import.** Not deferred — rejected on 2026-12-20 as not a clean design
  ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)): the constrained
  `limes-mcp` bridge already carries the protocol, a sixth import would duplicate registry,
  schema and allowlist policy in the host and guest and tie every harness rebuild to MCP
  evolution. The five imports stay final; the one-shell-round-trip and gateway-reachability
  limits of the bridge are accepted ([limitations](limitations.md)).
- **An approval step inside the loop.** It would make the harness decide, which is the one thing
  Freehand's design refuses. The gate belongs in the environment: no credential, no route, a
  workspace that can be thrown away, deployment files reviewed by a person.
- **A scheduler.** One root session per process; one human task is one agent boundary
  (optionally plus a sandbox); several tasks are several deployments. The console's `Launcher`
  starts them; the runtime still does not schedule them.
- **Host bind mounts as the file UX, or live folder sync.** Rejected as the primary shape: a
  live host directory would break the workspace-under-state-root invariant, is unavailable on
  Kubernetes, needs per-runtime daemon path mapping, has no grant/revocation story, and leaves
  no diff to review. Local folders enter as an uploaded snapshot (P2 host bridge, ADR 0034) and
  results leave as artifacts/diff ([ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md)).
- **A credential issuer in the runtime.** Minting tokens is a platform property; the runtime
  consumes what it is given.
- **A memory compactor.** The model owns its memory; deleting stale context is its decision.
- **A second execution boundary** is now a provider decision, not a new runtime subsystem:
  [ADR 0009](adr/0009-execution-sandbox-split.md) (OpenSandbox / optional bwrap), with
  [ADR 0004](adr/0004-execution-boundary.md) kept as the original trigger analysis.
