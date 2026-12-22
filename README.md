# Limes

A cloud-native, minimal agent runtime: **Freehand's philosophy, one loop as a MoonBit
WebAssembly component, a harness the model picks per subtask, and a boundary stack that
starts before the container.** The optional control plane is a single-operator MoonBit server
on MoonBack 0.9.0 that **always runs in a container**; `limes-console setup` / `start` is the
Linux host bootstrap for it, and single-host sessions are created through the Docker-compatible
**socket launcher** ([ADR 0030](docs/adr/0030-containerized-console-and-socket-launcher.md)).

| | |
|---|---|
| version | `0.20.0`: **P2 local-only host bridge** built on v0.19.3 — **Open a folder…** and **Save to folder…** through a loopback bridge started by the local host entry (Linux `limes-console`, Windows `tools/limes-launcher`), native picker, snapshot/save with skip/secret rules, SHA-256 verification and overwrite/changed-since-snapshot confirmation; local-only (`host_bridge: null` on K8s/remote); no DB migration (schema v4), no new audit action, golden 43 unchanged; the v0.19.3 CI/release map and full **Luna CSS Style API** UI (including the P2 panels) carry forward, and the v0.19.2/v0.19.1 **Proposals** and v0.19.0 tool-sedimentation Phase 1 features are unchanged |
| checks | **1825** offline shell checks (including **382** bridge-test checks and **122** deploy checks), **252** Rust tests and **698** MoonBit tests (including **84** UI js tests and **1,297** wire assertions; **436** console package tests) — no key, no network, no container (`just check`, ~1 min); plus **114** Node bridge/launcher tests in CI, golden **43/43** and **34** ADRs |
| CI | `.github/workflows/ci.yml` runs on `main` pushes, pull requests and manual dispatches only (not tags) with four parallel jobs: `test` (MoonBit workspace check/tests, console smoke + golden, full `just check` including `bridge-test`, edge, launcher/Node suite, import audit), `ui` (UI check/build + jsdom wire test), `integration` (Rust concurrency/provider tests) and `packaging` (dev images, both console variants, containerized console + socket-launcher smoke); `release.yml` runs on `main` and `v*` tags in four jobs (`verify` with full `just check` including `bridge-test`, `artifacts`, `integration` incl. Node launcher, then `publish` after all three pass, incl. the container smoke), publishes `edge`/`sha-*` on `main` and version tags on `v*`; tags run only `release.yml` |
| images | `ghcr.io/xudaotutou/limes` — Alpine + `libssl3` + static `limes`, `limes-mcp`, `limes-audit` and the dynamic-musl `limes-llm-gateway` (it dlopens `libssl.so.3` for HTTPS) + six harness components (minimal, plan, code, verify, research, code-moonbit; ~200 KB each); `ghcr.io/xudaotutou/limes-console` — the MoonBit control plane + browser UI + `git` (the Consolefiles copy `build/console/limes-console` + `build/ui`; P1b repository sources use the console image's git; the agent image stays git-free). `release.yml` publishes both on every `main` push (`edge`, `sha-*`) and on `v*` tags (version/latest). Built locally (or in CI's packaging job, not released to GHCR): `limes:code-moonbit` (`just image-code-moonbit`; Debian + MoonBit + `limes-forge` + `limes-toolhost`, ~490 MB) is the **builder image** for the Wasm tool loop, and `limes-toolhost:dev` (`just image-toolhost`; static `limes-toolhost` + `moonrun`, no compiler, no key) is the **toolhost service image** |
| licence | Apache-2.0 |

## What it is

Freehand showed that for frontier models the best harness is the one that decides the least.
Limes turns that into an architecture:

- the agent loop, its memory policy and its time budget live **inside a MoonBit component**;
- the loop exists **once**, as a library (`kernel/loop/`); a **harness** is a thin component that
  gives it a policy, and which harness runs a task or subtask is the **model's** decision at
  delegation time — the runtime fixes only the boundary it may choose within;
- a small Rust host supplies only what a component cannot have — a process, a disk, a socket —
  and decides nothing about the task, including which loop runs;
- the model's commands are ordinary `bash -lc` in a hardened rootless container;
- the provider key is leased from the console to a gateway sidecar, outside what those
  commands can read; the gateway only holds the lease in memory;
- **tools are Wasm artifacts, not kernel imports**: a session in the `limes:code-moonbit`
  builder image builds a tool with `limes-forge`. In Phase 1 of model-proposed tool
  sedimentation ([ADR 0033](docs/adr/0033-model-proposed-tool-sedimentation.md)) the model
  explicitly proposes it via `limes_control`/`tool.propose` (an MCP tool on the console, not
  a sixth import or an automatic capture); the console validates it, empty-permission
  pure-compute tools auto-activate (session scope by default; `LIMES_TOOL_AUTO_GLOBAL=1`
  allows shared), and anything requesting `fs`/`net`/`env`/`process` stays pending until the
  operator grants it through the **Proposals** view in the console UI or
  `/api/tool-proposals`. The operator pre-provisions
  `limes-toolhost serve --tools-dir <home>/tools/active` once; it serves each active tool at
  `/mcp/<name>` and never reads `console.db`. A tool-first session calls it through the
  constrained `limes-mcp` bridge. The manual `limes-toolhost register`/registry path remains
  for external MCP servers and manually served artifacts. There is no typed `tools` sixth
  import — the five imports stay final
  ([ADR 0029](docs/adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md));
- **files in and out of a console session**: a person attaches uploaded files to a new
  session, the console materializes them into the read-only seed under `sources/` before
  launch, the agent works in the throwaway copy, and `outputs/` deliverables plus explicitly
  pinned files are snapshotted as artifacts that outlive `ephemeral/`. P1a also adds **human
  files** for a running session — attached from the message composer, read-only at
  `/human/files/<name>` in the agent (not sources; no auto-message; no delete) — and
  **model-declared artifacts** through the optional model-written `outputs/artifacts.json`
  manifest (`from: "declared"`; `record_artifact` as a manifest, not an MCP tool). **P1b** adds
  **Git repository sources** (the console image carries `git` as a control-plane dependency;
  clone/push run in the launcher with a console-side token; URLs are `https`/`http`/`file`
  only, no SSH), **Projects** (persistent `{name, repo_url, ref?, instructions}` templates;
  instructions are written to `/human/project.md`, operator-authored and not prompt-injected;
  on K8s the Pod sees them only when the human claim is shared),
  **patch export** (`GET /api/sessions/{id}/export/patch` → `limes-<id>.patch`; 404 only
  before the host writes `workspace.diff`, a finished no-change session returns 200 with an
  empty attachment) and **person-initiated push** (`POST /api/sessions/{id}/push` → branch
  `limes/<session>` by default, no force; 409 `no changes to push` creates no branch). Host-owned file facts live in `console.db` (`file_sessions`, `sources`,
  `human_files`, `artifacts`, `projects` rows; schema v4 also holds the tool-sedimentation
  tables) with snapshot blobs under
  `files/<session>/artifacts/`, repo seeds (including `.git`) under `workspaces/<session>/`,
  and human-file bytes/`project.md` on the human channel, not in the agent-writable session
  record. A file/repo/project session is a shell session: the person must
  explicitly tick **Run commands** (`allow_shell`); attaching files or choosing a repo/project
  never grants shell. **P2** (v0.20.0) adds the **local-only host bridge**: on a local host
  entry the browser calls a loopback bridge directly to **Open a folder…** (native picker →
  summary/skipped → confirm → upload through the existing staging API as ordinary sources) and
  **Save to folder…** (artifacts/changed files → destination picker → plan → explicit
  overwrite/changed-since-snapshot confirmation → atomic write with relative paths preserved).
  The person's picker choice is the only path authority; the console server stays read-only and
  never learns a folder path; grants are in memory and no folder path or token is stored.
  There are **no host mounts and no live sync**; K8s/remote consoles have no bridge
  (`host_bridge: null`), and connectors (P3), PR creation, SSH, force push and a zip bundle
  remain future (P0/P0.1/P1a/P1b/P2 of
  [ADR 0031](docs/adr/0031-session-file-io-sources-workspace-artifacts.md),
  [ADR 0034](docs/adr/0034-local-host-bridge.md));
- the console is a MoonBit module on [MoonBack 0.9.0](https://github.com/moonbitlang/moonback)
  (`console/`, ADR [0010](docs/adr/0010-moonbit-console.md)): it serves the browser UI, reads
  the session files and starts sessions through a launcher, and owns the LLM provider
  registry and its credential lease. Its structured control-plane facts (launches,
  `request_id` idempotency, quota/retention inputs, console audit, file-facts metadata) live
  in one SQLite WAL database, `<home>/console.db` (schema v4), through the sixth console
  package `console/db`, which calls SQLite through `moonbit-community/sqlite3@0.2.5`
  (Apache-2.0; SQLite 3.49.1; native+wasm; transitive `moonbitlang/async`, declared 0.22.7 and
  resolved 0.22.11) ([ADR 0032](docs/adr/0032-sqlite-wal-control-plane-store.md), Phase 1 +
  P1a/P1b schema v2/v3 + tool sedimentation v4); session records, the gateway usage ledger,
  transcripts, the human channel (`inbox.jsonl`, human files, `project.md`), repo seeds,
  artifact snapshots, the MCP registry/catalogs, tool artifact bytes under `<home>/tools/` and
  the Git token (`git.token`/env) stay files/secrets; tool/build/grant/control-event rows are
  in `console.db`. The browser page shell is a base/token layer only (1,831 B) and every view
  is styled with the Luna CSS **Style API** (v0.19.3, completed from the v0.19.2 Proposals
  pilot: marker classes alongside generated atomic classes, one `#luna-css` sheet).
  It replaced the earlier Rust console, which served
  as the behaviour oracle during the port and is no longer in the tree; the Rust host,
  `crates/session`, `limes-mcp` and `limes-audit` stay.

There is one runtime. A human task is one **agent boundary**: the agent container/Pod, plus an
optional sandbox (a sibling container, a Pod, or a provider sandbox) when execution is split.
Inside the agent, `limes` runs one root session, and a session tree (sub-agents) lives in that
process. Several tasks are several deployments, never a built-in scheduler. Parallelism *inside* a task is the model's business, and the
runtime gives it a primitive for that: a task handle, a tree-wide budget, and a named loop to
delegate to.

What it refuses on purpose: a scheduler, per-command policy or approval, fixed command
timeouts, a compactor that edits the model's memory, and a plugin API or marketplace for loops
(the harness set is a launch-time list of files the operator names, not a distribution system).
Approval is not in the loop: the gate for dangerous actions belongs in the environment
(no credential, no route, a workspace nobody minds losing), not in the harness.

## Local-first: build and run the containerized console

The console is the local face of the runtime: a MoonBit control plane serving a static browser
UI, reading the sessions on this machine, and starting sessions through a launcher. It owns
the provider registry and the credential lease described in ADR 0016. Since
[ADR 0030](docs/adr/0030-containerized-console-and-socket-launcher.md) **the console server
always runs in a container**; the Linux host entry (`limes-console setup`/`start`/`down`)
bootstraps the `limes-console:dev` container, and single-host sessions are created through the
generalized **socket launcher** over the Docker-compatible Engine API. Windows/Kiri uses
`tools/limes-launcher` for the same shape; Kubernetes runs the same image as a Deployment with
`LIMES_LAUNCHER=k8s`. There are no installers or signed host binaries:

```sh
just moon-console        # build/console/limes-console (native host bootstrap; just moon-console-musl for static Linux)
just image               # limes:dev, the runtime image sessions run
just console-image       # limes-console:dev, the unified console image (with kubectl; just console-image-kiri for the slim build)
./build/console/limes-console setup   # probe runtime/socket, check both images, write config + key
./build/console/limes-console start   # start the console container, print URL + token once, open browser
./build/console/limes-console down    # stop and remove the owned console container
```

`start` blocks by default and removes the container it started on Ctrl-C/SIGTERM; `--detach`
leaves it running for `down`. There is no `status` subcommand on Linux (the Windows/Kiri
launcher has one). The console image is `limes-console:dev` everywhere;
`limes-console-kiri:dev` (`just console-image-kiri`) is an optional no-`kubectl` slim build.
The session image and the console image are separate (`--image`, `--console-image`), and
`setup` checks or pulls both.

**Runtime order and socket.** `setup` probes the local runtime in the order **kiri, docker,
podman** and an explicit `--runtime` never falls back. The socket is resolved as `--socket` >
`LIMES_CONSOLE_SOCKET` > Docker `/var/run/docker.sock` (Podman:
`$XDG_RUNTIME_DIR/podman/podman.sock`, root `/run/podman/podman.sock`); Kiri on Linux needs an
explicit/env socket — auto-detect skips it without one, and Windows/Kiri uses
`limes-launcher` instead. The socket launcher is `LIMES_LAUNCHER=socket` (the old `kiri-socket`
is an alias) with `LIMES_LAUNCHER_PROFILE=kiri|docker|podman`; the legacy host-CLI profiles
(`LIMES_LAUNCHER=local|kiri|docker|podman`) remain for compatibility, not as a deployment
shape. The console and every session's agent + gateway containers share the private
`limes-console-net` network (console alias `limes-console`); the gateway reaches the console at
`http://limes-console:18991`; an operator-run toolhost on that network serves the manual
path at `http://limes-toolhost:19876/mcp` and the Phase 1 active-directory path at
`http://limes-toolhost:19876/mcp/<name>` (`LIMES_TOOLHOST_URL=http://limes-toolhost:19876`).
Kubernetes remains the env-driven `serve` path with
`deploy/console.yaml` and `LIMES_LAUNCHER=k8s`.

**Where things live.** State defaults to `$LIMES_HOME`, else `~/.limes`
(`%USERPROFILE%\.limes` on Windows): `console.db` (+ `-wal`/`-shm`; SQLite WAL control-plane
store, schema v4: launches, idempotency, console audit, file-facts/`human_files`/`projects`
metadata, Git source rows, and tool-sedimentation `tools`/`tool_builds`/`capability_grants`/
`control_events`), `sessions/` (the session record), `files/` (host-only artifact snapshot
blobs; legacy `.imported` markers), `tools/candidates/` and `tools/active/` (host-owned
proposed/active tool artifacts; active is read-only for the operator toolhost), `ephemeral/`,
`human/` (`<session>/inbox.jsonl`, P1a `<session>/files/`, P1b `<session>/project.md`),
`workspaces/` (upload seeds under `sources/`; a repo session's clone and `.git` at the seed
root), `uploads/` staging, `audit/usage.jsonl`, `mcp/catalog.json` plus per-session
`mcp/catalogs/<session>.json` files, and (local hosts only, P2) the host bridge's
`host-bridge.json` pid/state file (`0600`; never the token, no folder path; removed by `down`).
`launches.jsonl`/`console-audit.jsonl` are legacy import
inputs only (`*.imported` after the one-time import). The DB needs a local POSIX filesystem
(WAL); back it up with SQLite `.backup`/`VACUUM INTO` or stop the console and copy DB +
`-wal`/`-shm`, and include the human channel (`human/`), repo seeds, snapshot blobs and
`tools/` in the same backup set; pushed branches live in the remote.
Config defaults to
`~/.config/limes` (`%APPDATA%\limes` on Windows): `config.json` (`runtime`, `command`,
`image`, `console_image`, `socket`, `ui_dist`, `listen`), `provider.key` and (for HTTPS Git
remotes) `git.token` (all `0600`, config dir `0700`). They are separate on purpose: the console container mounts state at
`/state` read-write and the config dir read-only at `/config`, and a session agent gets only
its own state, workspace seed and human channel — never the key directory.

**Files in and out.** A new session can take files (P0 of
[ADR 0031](docs/adr/0031-session-file-io-sources-workspace-artifacts.md)): the browser stages
each file through `POST /api/uploads` → `PUT /api/uploads/{id}/content`, the console
materializes the seed under `workspaces/<session>/sources/` and saves the source metadata in
`console.db` before launch, the agent works in the ephemeral copy, and deliverables are kept by
writing `outputs/`, pinning any file with **Keep as output**, or declaring them in the optional
model-written `outputs/artifacts.json` manifest (`from: "declared"`) — metadata in `console.db`,
snapshot blobs under host-owned `files/<session>/artifacts/`. While a session runs, the message
composer's **Attach file** adds **human files** to the human channel (`human/<session>/files/`,
read-only `/human/files/<name>` in the agent; not sources, no auto-message, no delete); they
share the source limits and need a running session (and the human claim on K8s). Human-channel
dirs are `0755` and files `0644` so the agent can read them even as a different uid under the
root bootstrap (`inbox.jsonl` is `0644` too); the mount stays read-only, the launcher is the
only writer, and the files are not secret. **P1b** adds **Repository** and **Project** source
modes in the New form (mutually exclusive with files and with each other): a repository is
cloned into the seed root (`.git` copied to the work copy, excluded from `workspace.diff`) by
the console image's `git` with a console-side token (`LIMES_GIT_TOKEN` /
`LIMES_GIT_TOKEN_FILE` / config-dir `git.token`; `LIMES_GIT_USERNAME`, default
`x-access-token`; never argv/logs/DB/sources/agent env; `https`/`http`/`file` only, no SSH);
a Project selects a saved repo+ref+instructions template and writes non-empty instructions to
`/human/project.md` (operator-authored, not prompt-injected; no live shared checkout). The
**Projects** view lists, creates, deletes and uses templates (no edit form; `PUT` is API-only);
a Git source row shows URL/ref/resolved commit; the
Files view adds **Download patch** (`GET …/export/patch` → `limes-<id>.patch`: 404 only before
the host writes `workspace.diff`; a finished session with no changes has an empty diff and
returns 200 with an empty attachment) and **Push branch** (`POST …/push`, default
`limes/<session>`, person action, no force; 409 `no changes to push` creates no branch). File/repo/project
sessions need `allow_shell`:
the **Run commands** toggle is off by default and attaching files or choosing a repo/project
does not tick it — the person ticks it and Create is blocked until they do (P0.1/P1b explicit
consent); the launcher's grant records `fsWrite = allow_shell`. The **Files** view shows
Sources / Workspace / Outputs / Diff with safe previews and bearer-header downloads. On
Kubernetes file sources and repo/project seeds need the shared session-storage claim
(`LIMES_LAUNCHER_STATE_PVC`). Human-file attach and messages need the human claim
(`limes-human-channels`; 501 when the launch record's `human_claim` is missing/mismatched);
`project.md` is written on the human channel and reaches the Pod only when that claim is
shared — without it the session still starts and works, but the agent does not see the file
(no separate refusal). `console.db` (schema v4, including tool rows/control events),
snapshot blobs, `tools/` and catalogs stay on the console's own `/state` PVC, not the shared
claim; the DB needs a local POSIX filesystem (WAL, single replica).

**Open a folder… / Save to folder… (P2).** On a **local host**, `limes-console start` and
`tools/limes-launcher up` start a loopback **host bridge** and pass its URL/token to the
console container, so authenticated `GET /api/host` reports
`{"files": <bool>, "host_bridge": {"url":"http://127.0.0.1:<port>","token":"<64hex>"}}`; on
K8s/remote/no bridge it is `host_bridge: null` (no bridge manifest/env/volume on K8s). The
browser talks to the bridge directly; the console server stays read-only and never learns a
host path. **Open a folder…** opens a host-owned native picker (Linux `zenity`/`kdialog`, or
`LIMES_HOST_BRIDGE_PICKER`/`--picker`; Windows PowerShell `FolderBrowserDialog`; `503` when no
picker exists), shows the walk summary and skipped entries (VCS/build dirs, symlinks,
non-regular/unreadable files and secret patterns are always skipped — no override), and on
**Snapshot N files** confirm reads the SHA-256 manifest and uploads each file through the
existing `POST /api/uploads` → `PUT …/content` staging path under its relative name; the
existing **Run commands** consent, Create, limits and rollback are unchanged. A host file
changed since the snapshot is a `409` fact on read (re-pick or remove it). **Save to folder…**
in the Files view picks artifacts (default checked) and/or changed workspace files (default
unchecked), chooses a destination through the picker, calls the bridge `plan` and shows
overwrite / changed-since-snapshot facts that require explicit **Overwrite and save**; writes
are atomic and preserve workspace-relative paths, never follow symlinks or traverse out of the
destination, and never auto-overwrite. Grants live in bridge memory (max 64; restart drops
them), `host-bridge.json` holds only `{pid,url,origins,started_at}`, and **no folder path,
grant or token enters `console.db`, audit or logs**. `console.db` stays schema v4 and the
eleven audit actions are unchanged: snapshot uploads use the existing `attach` audit on
Create, artifact downloads use `artifact_download`, and bridge export writes are not console
audit rows. The operator walkthrough is
[Files and outputs](docs/local-first.md#files-and-outputs),
[The local host bridge (P2)](docs/local-first.md#the-local-host-bridge-p2-open-a-folder--save-to-folder),
[Repository sources](docs/local-first.md#repository-sources-git-p1b) and
[Console state store](docs/local-first.md#console-state-store-sqlite-wal); the service view is
[Operations: Local host bridge](docs/operations.md#local-host-bridge).

**Before you expose it.** `start` publishes the console on `127.0.0.1` only and the console
has no TLS. The console is **single-operator**: one shared bearer token (`LIMES_CONSOLE_TOKEN`)
authenticates every `/api/*` request, and the optional `LIMES_CONSOLE_TOKEN_USER`
(default `operator`) labels the operator on records the console creates. There is no
per-user identity or role split, and owner fields are attribution only. The token `start`
prints is that shared credential: generated fresh on every run, printed once, never saved and
never put in the URL — paste it into the browser form. The console container mounts the
runtime socket and is **root-equivalent** (its token is in the container's environment, so
`docker inspect` shows it to anyone who can read the socket). P2's per-start **host-bridge**
token is likewise in the console container's environment (and only returned by authenticated
`GET /api/host`); it is loopback-only and grants folder pick/snapshot/save through the host
picker, so treat anyone who can read the container env as able to use the bridge. Provider credentials go only to
the gateway container: as a console lease when provider leasing is enabled, or through the
legacy launch path where it is passed by environment-variable name and never on the agent's
argv or in its environment. `setup` refuses a config dir or key inside `$LIMES_HOME`. A local
launch creates the usage ledger's directory and mounts it read-write at `/audit` in the
**gateway container only**, so the console's spend quota reads the gateway's hash-chained
`audit/usage.jsonl`. `start` fixes the audit file to `/state/audit/usage.jsonl` inside the
console container (a host `LIMES_AUDIT_FILE` is ignored, so the ledger stays on the state
root); a hand-run `serve` or legacy host-CLI launch may set `LIMES_AUDIT_FILE`, keeping its
basename under `/audit` (its directory must be `<home>/audit` or a subdirectory of it, or a
directory outside `LIMES_HOME`). `start` forwards the safe operator settings
(`LIMES_CONSOLE_TOKEN_USER`, `LIMES_MAX_SESSIONS_PER_OWNER`,
`LIMES_MAX_SPEND_USD_PER_OWNER`, `LIMES_RETENTION_DAYS`) when set. Soft stop for a socket
session sends the Engine API
`kill?signal=SIGUSR1` to the agent container (`limes` is PID 1); Kubernetes stays 501 and the
legacy local backend keeps `host.pid` + `SIGUSR1`. **Kiri is root-equivalent**, but its
profile does accept `--user`: launcher profiles run the agent as `LIMES_LAUNCHER_USER`
(default `1000:1000`; `0:0` runs it as root; Podman adds `--userns=keep-id`), and a host
bootstrap run as root on Linux runs the console container as `0:0` and hands the session,
ephemeral and audit directories to the container users (`sessions/<id>` and `ephemeral/<id>`
to `LIMES_LAUNCHER_USER`, the audit directory and an existing ledger to `1000:1000`); a
non-root bootstrap runs the console as the host uid:gid with the socket group and does no
chown. That selects the process uid inside a container — it does not make Kiri a strong
boundary, so treat agents launched through Kiri as downweighted, with a disposable workspace
and no host secrets. None of this replaces the gateway boundary. The operator guide — every
flag, the config schema, key selection, socket/image probing, mounts, MCP/toolhost recipe,
stopping/deleting sessions, runtime notes, troubleshooting and what is not covered — is
[Local-first console](docs/local-first.md); the Windows/Kiri entry is
[Console on Windows and Kiri](docs/kiri-local.md). The full rationale is
[ADR 0010](docs/adr/0010-moonbit-console.md) and
[ADR 0030](docs/adr/0030-containerized-console-and-socket-launcher.md).

## Architecture

```
[ host machine ]
  └── rootless, hardened containers                                    ← boundary 1: OS
        │
        ├── agent container ──────────────────────────────────────────────────────────
        │     │   image: limes:dev, or limes:toolbox for a session that needs jj
        │     ├── limes  (Rust, static musl, 13.0 MB)                 ← boundary 2: system host
        │     │     embeds wasmtime 51; supplies capabilities, makes no decisions
        │     │     one root session per process; a session tree lives in it
        │     │     several tasks are several containers
        │     │     each command runs in its own user+PID namespace (ADR 0004)
        │     ├── limes-agent.component.wasm       (MoonBit, 200 KB)   ← boundary 3: logic host
        │     │     the `minimal` harness: the loop with no extra policy
        │     │     imports 5 typed capabilities, exports run/prompt/version
        │     ├── limes-harness-plan.component.wasm (MoonBit, 201 KB)
        │     ├── limes-harness-code/verify/research/code-moonbit.component.wasm
        │           the `plan` harness: the same loop, a different policy
        │
        └── gateway container, sharing only the agent's netns          ← boundary 4: credential
            limes-llm-gateway (MoonBit, native; dynamic musl in the image, ~1.7 MB,
                               dlopens libssl.so.3; host build is dynamic glibc)
            injects the leased provider credential, forwards model calls, runs no commands
            local launches mount only its usage-ledger directory at /audit (never the home)
```

| layer | only job | does not |
|---|---|---|
| container | keep damage inside | reason, schedule, decide |
| `limes` | run commands, persist the transcript, call the model, meter spend | parse model text, choose strategy, hold the credential |
| MoonBit component | loop, decide, remember, choose deadlines, fan out, choose the next subtask's harness | spawn processes, open sockets, touch the disk |
| gateway | hold the key, add the auth header, forward one request | run a command, read a file, retry |
| the model's command | run, observe its own namespace, die with its process group | see `limes`, signal it, outlive its namespace |

The full contract — all five imports, what a turn's flow looks like, and what the toolchain
actually allows — is in **[docs/architecture.md](docs/architecture.md)**. The diagram is the
default Tier 0 shape (one container); the optional sandbox boundary and the deployment Tiers are
[ADR 0009](docs/adr/0009-execution-sandbox-split.md). The **console** is a separate container
in every deployment shape (on `limes-console-net` locally, a Deployment on Kubernetes); the
host only bootstraps it and supplies the runtime socket or cluster — see
[Where things run](docs/architecture.md#where-things-run-the-console-container-and-the-launcher-seam).

## Harnesses: the model picks the loop

Freehand's finding is that a preset fixed *before* the model sees the task is a crutch for a
weak model and a cage for a strong one. This runtime answers that one level up: the operator
names a **set** of loops, and the model chooses one when it delegates.

```bash
# two loops available to this run; the run's own component is `minimal` by default
export LIMES_HARNESSES="plan=$PWD/build/components/limes-harness-plan.component.wasm"
```

```json
{"action":"task","op":"spawn","kind":"agent","harness":"plan",
 "spec":"split the migration into ordered steps, then do step one"}
```

- **Every delegation names a harness.** A missing or unknown name is a refused turn that lists
  the set; a `shell` task may not name one. There is no silent default for an agent task.
- **The choice cannot buy a capability.** Each harness is loaded with the same linker and has
  the same five imports, no WASI. The tree budget, the credential boundary and the ledger are
  runtime properties, not properties of the loop.
- **The choice is evidence.** The session record carries `harness` and the component's digest,
  `log/tasks/index.jsonl` records which harness ran each subtask, `limes doctor` lists the set,
  and the console shows the loop on the session and on every delegated subtask.
- **The root's loop is still the operator's.** `limes run` starts one root session on one
  component. With sub-agents enabled and another loop offered, the model may hand the whole
  task to that loop — a spawn, not a switch — so the root's record still says `minimal`.
- **The contract has a version, and the harness set follows it.** The five imports are `work`,
  `control`, `memory`, `llm` and `state` (`limes:agent@0.3.0`, which adds the streaming and
  stop/hang shapes inside `work`); a harness component built for `0.2.0` (or the earlier
  seven-import `0.1.0`) must be rebuilt before this host can load it.

It is not a plugin market and not a hot swap: the set is files the operator names at launch, a
running session never changes loop, and a second harness is not yet pinned by its own digest —
only recorded. [ADR 0008](docs/adr/0008-harness-selection.md) argues the decision and lists the
revisit triggers.

**Implemented, experimental (opt-in).** Two capabilities now have code behind them, and neither
is a new component or a host route. First, whole-task delegation reaches the root: with
`--allow-subagents` and at least two loops offered, `minimal`'s prompt tells the model it may
spawn an agent task naming another loop with the *entire* task as its spec, wait for it, and
return the child's summary. The root still runs the launch component (`meta.json` says
`minimal`), the child's record carries the harness it ran, and nothing is hot-swapped. Second,
four profile loops exist as components over the same shared loop and the same five imports,
with no WASI: `code` (CodeAct: act by writing and running code), `verify` (draft, verify with
real commands and tests, revise), `research` (scope, gather, read, synthesise, cite) and
`code-moonbit` (CodeAct for this repository's own MoonBit code). The components are in the
`limes:dev` image under `/opt/limes/`; a run opts in by naming them. `code`/`verify` need a
toolchain-carrying image; `limes:code-moonbit` ships MoonBit, and the profile's prompt also
checks/installs it at runtime when the base image lacks it (an install can fail offline):

```bash
export LIMES_HARNESSES="code=/opt/limes/limes-harness-code.component.wasm,\
verify=/opt/limes/limes-harness-verify.component.wasm,\
research=/opt/limes/limes-harness-research.component.wasm,\
code-moonbit=/opt/limes/limes-harness-code-moonbit.component.wasm"
```

`code` and `verify` need a toolchain-carrying image and a writable workspace; the default
image has bash and coreutils, not a compiler. `limes:code-moonbit` preinstalls MoonBit;
`research` has no typed embedding or retrieval import, so it reads and cites with ordinary
commands and MCP. None of the four has passed the bench gate.

**Next, and not implemented.** The selector — a loop that chooses a loop when the model
declines — and consensus between two loops are still designs, not code. [Roadmap](docs/roadmap.md)
has the order and the bench gate; [limitations](docs/limitations.md) has what is missing.

## Three ways in

The runtime has no interface of its own: a session is a directory and one process owns it.
Three clients drive it, and they differ only in what they need to exist.

| door | what it is | needs a service | starts sessions |
|---|---|---|---|
| terminal | `limes run` / `watch` / `say` / `stop` | no — the files are enough | `limes run` |
| browser | one static ES module (MoonBit + luna) served by the MoonBit console | a console and the shared token | `POST /api/sessions` |
| API | the console (`limes-console` on MoonBack), JSON over HTTP | a console and the shared token | through a `Launcher` |

The browser and API doors share one bearer token for the single operator; whoever holds it can
see every session record under the console's home. The terminal door needs no service at all.
Who writes which file, what counts as evidence and why the browser cannot touch the disk is
[the control plane](docs/architecture.md#the-control-plane-three-doors-one-data-model).

## Security posture

The boundary stack — the *limites*, the Latin plural of *limes* — is ordered by leverage.
Each layer fails differently, so none of them can be dropped — but the first two are where
the effort belongs.

| # | layer | here | if it fails |
|---|---|---|---|
| 1 | **credential lifecycle** | the console owns provider/MCP credentials and leases them to a gateway the sandbox cannot read; nothing else long-lived is meant to be present | a key outlives its purpose, or was too broad |
| 2 | **reachability** | one directory mounted, no `$HOME`, no docker socket; `scripts/workspace-scan.sh` reports secrets in it before a run | a `.env`, an `.npmrc`, a token in `.git/config` |
| 3 | **container** | rootless, uid 1000, no capabilities, read-only root filesystem | shared kernel: it stops namespace-level damage, not everything |
| 4 | **availability limits** | `--memory`, `--cpus`, `--pids-limit` | none of these is a leak control; they keep the host up |

Two things follow, and both are in the code: the agent's container is scanned for secrets
before it starts (`STRICT=1` refuses), and `LIMES_AGENT_SHA256` pins the run's own component,
so a run refuses bytes that are not the ones you meant. For console-managed deployments the
console owns the provider registry and credential files (`LIMES_PROVIDER_CONFIG_FILE`,
`LIMES_PROVIDER_SECRETS_DIR`, or the local `provider.key`), and leases one provider to the
session gateway; the gateway injects it and the agent never receives it. Legacy deployments
that have not enabled provider leasing still use the per-gateway key path. The console is
single-operator: its API is protected by one shared bearer token, not per-user accounts or
roles, so expose it only behind a TLS proxy you trust. The console container mounts the
runtime socket and is **root-equivalent**; the token lives in its environment and there is no
TLS in the console process. **Kiri is root-equivalent**: its 0.3.3 profile passes `--user`
(verified with `1000:1000` and `0:0`; the default remains `1000:1000`), and a root bootstrap on
Linux runs the console container as `0:0` and chowns the writable session, ephemeral and audit
directories to the container users, but that selects a uid inside a container Kiri does not
strongly isolate — agents launched through it are still treated as downweighted: a disposable
workspace, no host secrets, a key scoped to the experiment. The reasoning, including what is
deliberately *not* built (an approval step, a credential issuer), is
[ADR 0005](docs/adr/0005-security-posture.md), [ADR 0030](docs/adr/0030-containerized-console-and-socket-launcher.md).

## Quick start: one session in containers

The local console path is above; this section drives one session with Compose. Three commands.
Requirements: a container runtime with Compose (Docker Compose v2, or `docker-compose` over
podman), a provider key, and the build toolchain from [Development](docs/development.md) to
build the image once.

```bash
just image                                   # ~2 min: the Alpine image, both components inside
export LIMES_API_KEY=sk-... LIMES_MODEL=<a model your endpoint serves>
docker compose -f deploy/compose.yaml up     # one session; it ends by itself
```

What you get: the session's summary on stdout, its exit code, and everything it wrote in
`workspace/`. The session itself is **not** there: it lives in a separate `limes_state`
volume (`/state/sessions/<id>/`), and that record survives losing the workspace. It is the
host's word, not proof against a hostile model — the chain makes an edit visible, it does not
prevent one ([limitations](docs/limitations.md), [audit](docs/audit.md)). Already have an
image? Skip the first command and set `LIMES_IMAGE=your/tag`.

Two containers, one network namespace: the **agent** runs the model loop and the model's
`bash -lc` commands with no credential and no capabilities; the **gateway** receives the
leased credential and forwards model calls on `127.0.0.1`. Both run from the same image and share nothing else.

A session that needs local version control runs the **toolbox** image instead
(`just image-toolbox`, 63 MB): the shipped runtime plus Jujutsu, deliberately without git and
without a remote — local history only, publishing stays outside the sandbox
([ADR 0007](docs/adr/0007-tools-and-verification.md)).

```bash
LIMES_TASK="inspect this repository and write a report" WORKDIR=/srv/project \
  docker compose -f deploy/compose.yaml up
```

### Kubernetes

The same two containers as one Pod (containers in a Pod already share a network namespace):

```bash
kubectl --context <context> create secret generic limes-credentials --from-literal=provider-key="$LIMES_API_KEY"
kubectl apply -f deploy/kubernetes.yaml
kubectl logs -f limes-session -c agent
```

The Pod reaches `Succeeded` by itself. Without a cluster, the same manifest runs on a single
host: `podman play kube deploy/kubernetes.yaml` (see [deploy](docs/deploy.md)).

### Without containers

For development and for the offline suite:

```bash
just check                                   # 1825 shell checks (incl. 382 bridge-test, 122 deploy), 252 Rust tests and 698 MoonBit tests, no key, no network, no container (~1 min)
just bridge-test                             # P2: built Linux host bridge E2E with a scripted picker (382 assertions; also in just check)
just host-agent "write a hello world in Go and run it"
```

A scripted model replays a session with no key at all — this is how every test is driven:

```bash
cat > /tmp/mock.txt <<'EOF'
{"action":"exec","shell":"printf 'hi\n' > out.txt","timeout_s":10}
{"action":"done","summary":"wrote out.txt"}
EOF
LIMES_MOCK=/tmp/mock.txt LIMES_AGENT_COMPONENT=$PWD/build/components/limes-agent.component.wasm \
  ./target/release/limes run "write a greeting"
```

`limes doctor` says which component and harness set a run loads, and how processes are owned;
`limes sessions
limes journal night-1                 # inspect host-owned durable facts` lists what a machine has run; `limes watch` follows a live one.

## What's implemented

A short list; each line names the document that argues it.

**The runtime**

- **One loop, loadable harnesses** — the loop is a MoonBit component (`kernel/loop/`), and a
  harness is a policy component over it (`minimal`, `plan`, and the experimental `code`,
  `verify` and `research`). The model names a harness when it delegates, and it may hand over
  the whole task; every harness has the same five imports and no WASI, so the choice cannot buy
  a capability ([ADR 0008](docs/adr/0008-harness-selection.md)).
- **A spend ceiling per tree** — every agent under a session charges one counter, so a
  sub-agent cannot spend what its parent already used, and the meter reports the tree's spend.
- **Async WIT + owned processes** — `execute`, `execute-until`, `execute-stream`, `spawn`,
  `complete` and `recv` are `async func` on one tokio runtime; every command gets a process
  group, a deadline that kills the group, a subreaper sweep for escapees, and (where the host
  allows it) its own user+PID namespace
  ([ADR 0002](docs/adr/0002-rust-host.md), [ADR 0004](docs/adr/0004-execution-boundary.md)).
- **Streaming commands and early stops** — WIT 0.3.0's `execute-stream` delivers raw chunks to
  the guest loop and ends with one `finished`/`failed` event; the guest can drop the stream to
  stop the command's process group. `stop_on` accepts a string or a list of patterns and
  `hang_s` stops a silent command, and a live `<session>/log/live-command.txt` lets `limes watch`
  tail output while a command runs. What the model sees is unchanged — it still gets the
  result at the end of the turn ([ADR 0027](docs/adr/0027-streaming-observations-implemented.md)).
- **One task lifecycle** — background commands and sub-agents share spawn/poll/wait/cancel; the
  outcome is on disk and survives a restart.
- **A provider layer, not a framework** — OpenAI and Anthropic shapes, retries honouring
  `Retry-After`, typed error codes, context window from the endpoint
  ([contract](docs/architecture.md#the-model-layer)).
- **Sessions as data** — transcript is the model's memory, `meta.json` and the task ledger are
  the record, one owner per session via `flock`, `ship`/`adopt` between nodes.
- **A sandbox seam, not a sandbox product** — `LIMES_SANDBOX=local|auto|opensandbox`: the
  executor sits behind a `SandboxProvider` SPI; the OpenSandbox client is mock-tested and its
  real integration is deferred for now, while the active path is the local form (bubblewrap +
  per-command namespaces) and the **Wasm tools closed loop**. The loop is closed
  ([ADR 0029](docs/adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)): a session in
  the `limes:code-moonbit` builder image builds and tests a tool with `limes-forge`; the
  the model may propose it explicitly through `limes_control`/`tool.propose` (Phase 1,
  ADR 0033), with pure-compute auto-activation and operator capability grants (the console's
  **Proposals** view or the API); the operator
  pre-provisions the directory-serving toolhost once and serves active tools at
  `/mcp/<name>`, while the manual `limes-toolhost register` path stays for external/manual
  artifacts; a tool-first session calls tools through the constrained `limes-mcp` bridge. A typed `tools`
  sixth import was **rejected** as not a clean design — the five imports stay final and the
  bridge is the call path. In-house Wasm **workloads** are **deferred** — adopt a mature
  open-source runtime later ([ADR 0009](docs/adr/0009-execution-sandbox-split.md),
  [ADR 0028](docs/adr/0028-wasm-workloads-deferred-adopt-oss.md), [Wasm workloads](docs/wasm-provider.md)).
  The consumer path keeps the Kiri/Docker container pair without K3s and narrows the shell with
  `bwrap` inside the agent container; a separate Wasm runtime container is part of that
  deferred, mature-runtime route.

**Driving a session**

- **A control plane, not a second runtime** — a MoonBit server on MoonBack 0.9.0
  (`console/`, six packages including a SQLite WAL store) with a JSON API over a machine's
  sessions; always runs in a container and starts sessions through a launcher: the
  single-host **socket launcher** (`LIMES_LAUNCHER=socket`, profiles Kiri/Docker/Podman),
  Kubernetes (`k8s`), or `none` for read-only; the legacy host-CLI profiles stay for
  compatibility. It holds no provider key and
  shows the harness that ran a session and each delegated subtask
  ([ADR 0006](docs/adr/0006-console-control-plane.md), [ADR 0010](docs/adr/0010-moonbit-console.md),
  [ADR 0030](docs/adr/0030-containerized-console-and-socket-launcher.md)). Launches,
  idempotency, console audit and file-facts metadata live in `console.db` (Phase 1 of
  [ADR 0032](docs/adr/0032-sqlite-wal-control-plane-store.md)); session records, the usage
  ledger, MCP registry/catalogs, tool artifact bytes and snapshots stay files (tool/build/
  grant/control-event rows are in the DB).
- **A local-first console in a container** — `limes-console setup` probes Kiri/Docker/Podman,
  resolves the runtime socket, checks or pulls the session image and the console image,
  and writes `config.json` + a `0600` `provider.key` outside `$LIMES_HOME`; `start` creates the
  `limes-console:dev` container on `limes-console-net`, waits for health, prints the URL and a
  one-time token, opens the browser and blocks (`--detach` returns after printing and does not
  open the browser); `down` removes it; `serve` is
  the in-container env-driven mode. Windows/Kiri uses `tools/limes-launcher` for the same shape
  ([local-first](docs/local-first.md), [console on Windows and Kiri](docs/kiri-local.md)).
  Soft stop for a socket session is Engine API `kill?signal=SIGUSR1` to the agent container;
  K8s stays 501. The local `start` state root must support SQLite WAL (a local POSIX
  filesystem; Windows/Kiri: a WSL ext4/Kiri volume, not DrvFs), and the console is one replica.
- **Two other doors** — a browser page that can start and stop sessions and shows the console's
  registered tool artifacts (name, version, digests, permissions, visibility, allowlist), and
  `limes watch`/`say`/`stop` for a terminal with no service at all; `watch` follows the
  timeline and tails a running command's live output.
- **Files in and out** — attach uploaded files to a new session, **Open a folder…** (local
  host bridge: native picker → summary/skipped → confirm → the folder's files are staged and
  attached as ordinary sources; local-only, no mount/live sync), choose a **Git repository**
  or a **Project** (the console image carries `git`; clone/push run in the launcher with a
  console-side token; `https`/`http`/`file` URLs only, no SSH), add **human files** to a
  running session from the composer (read-only `/human/files/<name>` in the agent; `0755`
  dirs/`0644` files so a different-uid agent can read them; no auto-message, no delete; not
  secret), read Sources / Workspace / Outputs / Diff, safely preview or download files, export
  the diff as `limes-<id>.patch`, push a branch as a person (`POST …/push`, default
  `limes/<session>`, no force; `git_push` audit, no PR/`gh` yet), **Save to folder…** (choose
  artifacts/changed files → destination picker → plan → explicit overwrite/
  changed-since-snapshot confirmation → atomic write preserving relative paths; local-only),
  and keep deliverables by writing `outputs/`, pinning a file (**Keep as output**) or
  declaring them in the optional model-written `outputs/artifacts.json` manifest
  (`from: "declared"`); artifacts are snapshotted host-owned under `files/<session>/` so they
  outlive `ephemeral/`. A Project's instructions are written to `/human/project.md`
  (operator-authored, not prompt-injected; no live shared checkout; deleting a project leaves
  sessions untouched). File/repo/project sessions require `allow_shell`, which the person
  ticks explicitly (attaching/choosing never does); K8s needs the shared session-storage claim
  (`LIMES_LAUNCHER_STATE_PVC`) for sources and repo seeds. Human-file attach and messages need
  the human claim (`LIMES_LAUNCHER_HUMAN_PVC`; 501 when the launch record's `human_claim` is
  missing/mismatched), and `project.md` reaches the Pod only when that claim is shared —
  without it a project session still starts and works, but the agent does not see the file
  (no separate refusal). File facts, projects, tool rows and `console.db` (schema v4) stay on
  the console's own PVC; `GET /api/host` reports `files` and `host_bridge: {"url","token"}` on
  a local host entry with the bridge running, `host_bridge: null` on K8s/remote (P0/P0.1/P1a/
  P1b/P2 of [ADR 0031](docs/adr/0031-session-file-io-sources-workspace-artifacts.md),
  [ADR 0034](docs/adr/0034-local-host-bridge.md); P3 connectors pending).
- **A single-operator console** — one shared bearer token (`LIMES_CONSOLE_TOKEN`)
  authenticates every `/api/*` request; `LIMES_CONSOLE_TOKEN_USER` (default `operator`)
  labels the operator. Owner fields on launches, audit rows, quotas and the gateway ledger are
  attribution for that operator, not access control; retention report/prune are available to
  the authenticated token holder ([the console](console/README.md), [local-first](docs/local-first.md)).

**What is left behind**

- **A workspace the session cannot keep** — `--ephemeral` copies the tree in and returns a
  diff; `--apply` is a person's flag ([workspace](docs/operations.md)).
- **A verifiable ledger, not a log** — every model call is a hash-chained line in the gateway's
  `usage.jsonl`, and every command is a chained line in `<session>/exec.jsonl`;
  `limes-audit verify` recomputes both from raw bytes ([audit](docs/audit.md)).
- **Deployment manifests and an image** — Compose and a Kubernetes Pod over the same pair of
  containers, plus the experimental OpenSandbox provider profiles; the image ships both
  components and `libssl3` ([deploying](docs/deploy.md)). The gateway is built twice — dynamic
  glibc for the host/tests and dynamic musl for the Alpine image — because its TLS client
  dlopens `libssl.so.3` at run time ([gateway](gateway/README.md)). The **unified console
  image** `limes-console:dev` is the static MoonBit console plus the browser UI and `kubectl`;
  it runs the local socket stack and the K8s Deployment (`limes-console-kiri:dev` is an
  optional no-`kubectl` slim build), and the Consolefiles copy `build/console/limes-console`
  and `build/ui`. The Wasm tool loop has its own two images: the `limes:code-moonbit` builder
  image and the `limes-toolhost:dev` service image (held off public networks; its `serve`
  executes artifacts), both built by `just` and CI's packaging job. The local containerized
  console + socket launcher is checked by `just console-container-test` in CI's `packaging`
  job and release's `publish` job (Docker only; not in `just check`).
- **Measured, not asserted** — **1825** offline shell checks (including the **382**-check
  bridge E2E and **122** deploy checks), **252** Rust tests and **698** MoonBit tests in
  `just check` (v0.19.3's 1441 / 252 / 662 plus the P2 bridge, deploy and test additions),
  plus **84** UI js tests and **1,297** wire assertions, **114** Node
  bridge/launcher tests in CI, golden **43/43** and **34** ADRs; a
  benchmark suite that measures the harness rather than the model, and a three-arm runner for
  the model-chosen harness ([verification](docs/verification.md), [benchmarks](docs/benchmarks.md)).

## Documentation

**Using it**

| doc | what it covers |
|---|---|
| [Release notes v0.20.0](docs/releases/v0.20.0.md) | what shipped in this release: **P2 local-only host bridge** on the v0.19.3 base — loopback bridge in the Linux `limes-console` and Windows `tools/limes-launcher` lifecycle, token/URL via env + authenticated `GET /api/host` (`host_bridge` object; `null` on K8s/remote), native picker, **Open a folder…** snapshot (skip/secret rules, SHA-256 manifest, re-verified reads, `409` changed-since-snapshot, limits), **Save to folder…** (plan, overwrite/changed confirmation, atomic writes, path/symlink safety), browser-orchestrated flows reusing upload/staging/session APIs, in-memory grants, no DB/audit change (schema v4, eleven actions), Freehand check, upgrade notes and verification; the v0.19.3 CI/release map (tags run only `release.yml`) and all-Luna CSS architecture carry forward |
| [Release notes v0.19.3](docs/releases/v0.19.3.md) | what shipped in the previous release: faster CI/release (tags run only `release.yml`; CI `test`/`ui`/`integration`/`packaging`, release `verify`/`artifacts`/`integration`/`publish`; measured wall times, coverage map, validation findings) and all remaining UI views on the **Luna CSS Style API** (base-only 1,831 B page shell, 225 `@css.Style` values / 199 class helpers, 8,219 B `#luna-css`, 73 js tests / 1,131 wire assertions, bundle tradeoff); no behaviour/API/backend/DB/env change; verification, upgrade and CI-context notes |
| [Release notes v0.19.2](docs/releases/v0.19.2.md) | what shipped in that release: the frontend styling refactor — **Luna CSS Style API** pilot for the **Proposals** view, marker classes + atomic atoms, one-shot `#luna-css`, 106 static file/Projects/human/git rules moved into the page shell, `files-styles` injection removed; measured bundle/page sizes, 67 js tests / 910 wire assertions, no behaviour/API/backend/DB/env/DOM/copy/policy change; verification and upgrade notes (historical; updated in v0.19.3) |
| [Release notes v0.19.1](docs/releases/v0.19.1.md) | what shipped in that release: the Phase 1 tool-approvals UI — the operator **Proposals** view (facts, grant/reject/revoke, Freehand copy), UI bundle and 62 js tests / 862 wire assertions; no backend/DB/API change; verification and upgrade notes |
| [Release notes v0.19.0](docs/releases/v0.19.0.md) | what shipped in that release: model-proposed tool sedimentation Phase 1 — `limes_control`/`tool.propose`, validation and capability grants, operator `/api/tool-proposals`, `console.db` schema v4, toolhost `--tools-dir`, per-session catalogs, deployment, upgrade notes and verification |
| [Release notes v0.18.0](docs/releases/v0.18.0.md) | what shipped in that release: session file I/O (sources, human files, declared artifacts, Git, Projects, patch export/push), the SQLite WAL control plane `console.db` (schema v3), deployment, fixes, upgrade notes and verification |
| [Local-first console](docs/local-first.md) | the containerized local console: build images, `limes-console setup`/`start`/`down`/`bridge`, `--detach`, the socket launcher, config/key, mounts/user/ownership, `limes-console-net`, **Files and outputs** (attach flow, **P2 local host bridge: Open a folder… / Save to folder…**, native picker/`zenity`/`kdialog`/`LIMES_HOST_BRIDGE_PICKER`, skip/secret rules, SHA-256 re-verification and changed-since-snapshot, limits, **Git repository sources**, **Projects**/`project.md`, **human files on `/human/files`**, **declared artifacts via `outputs/artifacts.json`**, **patch export** and **push**, `sources/`/`outputs/`/Keep, Sources/Workspace/Outputs/Diff, safe previews, shell requirement, limits, storage/retention, K8s shared + human claims, `/api/host` `host_bridge` object), **Console state store `console.db`** (SQLite WAL, schema v4/migration, legacy import, backups, WAL filesystem/replica limits), the Tools operator recipe (model-proposed tools, **Proposals** view or `/api/tool-proposals` grants, one-time directory-serving toolhost, register, MCP mounts, hot add), soft stop, troubleshooting (including bridge 503/409), limits, legacy host-CLI notes |
| [Console on Windows and Kiri](docs/kiri-local.md) | the same containerized shape on Windows/Kiri: the `tools/limes-launcher` host entry, path mapping, socket/`GroupAdd`, default `limes-console:dev` image, soft stop, MCP network, limits |
| [Deploying](docs/deploy.md) | the unified shape (socket launcher vs Kubernetes), Compose, Kubernetes and podman; the OpenSandbox provider profiles; the toolbox; the `limes:code-moonbit` builder image, `limes-toolhost` service image and `limes-console:dev` console image; toolhost on `limes-console-net` |
| [Operations](docs/operations.md) | running, the terminal door, sessions and moving them, **local host bridge** (lifecycle/state file/pid/`down`, `LIMES_HOST_BRIDGE_*` env, picker/limits, no DB/audit rows, K8s `null`, troubleshooting 503/409), **session files and outputs** (state-root layout, create-with-files, Git repo sources/`repo` mode, Projects/`project.md`, human files/`human_files`, declared manifest, patch export, person-initiated push, **eleven audit actions** `attach`/`artifact_pin`/`artifact_download`/`human_file`/`git_push`/`project_create`/`project_update`/`project_delete`, token setup, limits, K8s storage prerequisites, backup/growth, deletion), **console state store `console.db`** (tables, WAL/pragmas, **schema v4/migration**, ownership, legacy import, backup/restore, retention/quota from the DB, K8s/Windows), the credential gateway, the Wasm tool loop (model-proposed `tool.propose`, **Proposals** view or `/api/tool-proposals` grants, one-time `--tools-dir` toolhost, `limes-toolhost register`, `LIMES_ALLOW_FORGE`, MCP env), every command |
| [The console](console/README.md) | the MoonBit control plane: six packages including `console/db`, API (including the session-file routes: uploads, sources, human files, workspace, diff, artifacts, `/api/host`, `/api/projects`, `/export/patch`, `/push`), `console.db` tables/WAL/schema v4/legacy import, human files, Git sources/Projects/`project.md`/token boundary, the declared-artifact manifest, the `/mcp` control endpoint and `/api/tool-proposals`, per-session catalogs, launcher backends, file-store and DB write ownership, the streaming-upload exception, single-operator token authentication, what it refuses |
| [The gateway](gateway/README.md) | the credential sidecar: the two build artifacts (dynamic glibc for host/tests, dynamic musl for the image), why TLS needs a matching libc/OpenSSL, and the offline HTTPS smoke |
| [The optional edge](edge/README.md) | MoonBit protocol adapters: OpenAI/Anthropic, ACP, A2A and Agent Skills over the console's existing session API; no loop policy moves outward |
| [The browser UI](ui/README.md) | the static page: token bootstrap, build, the **CSS architecture** (base-only page shell + every view, including the P2 Open a folder / Save to folder panels, via the v0.19.3 Luna CSS Style API), the luna notes that matter, the P2 **Open a folder…** / **Save to folder…** views + bridge client (DOM ids, CORS token, flows, no-bridge facts, Freehand), and the Phase 1 **Proposals** view (facts, grant/reject/revoke, Freehand copy, DOM ids; 84 js tests / 1,297 wire assertions) |
| [Skills](skills/README.md) | a read-only catalog the model opens only when a task matches |
| [MCP](docs/mcp.md) | external and Wasm tool artifacts through the gateway: the console owns the registry and credentials, each session gateway leases them, the client holds no credential; the tool loop is closed (builder image, model-proposed `limes_control`/`tool.propose`, grants in the console's **Proposals** view or `/api/tool-proposals`, one-time `--tools-dir` toolhost and per-tool URLs, manual `register`, hot reload, containerized local env on `limes-console-net`, `limes-toolhost` image), no typed `tools` import, OAuth refresh and a stateful SSE client still pending |
| [The human side](human/README.md) | the one file a person writes, and why the model cannot |

**How it works**

| doc | what it covers |
|---|---|
| [Architecture and contract](docs/architecture.md) | the four boundaries, the control plane, all five imports, a turn's flow, the meter |
| [Schemas](schemas/README.md) | the cross-language JSON Schemas, the shared manifest corpus, and why validating a manifest is a format check, not a permission |
| [The session reader](crates/session/README.md) | the Rust reader the CLI uses: layout, timeline, the human channel; the MoonBit console has its own `console/session` |
| [Async WIT, in depth](docs/async-architecture.md) | what the async ABI changed in the runtime, measured; its limits and mechanics |
| [Verification](docs/verification.md) | exactly what the **1825** shell checks, **252** Rust tests and **698** MoonBit tests cover (plus 84 UI js, 1,297 wire, 114 Node), including the P2 local host bridge layers |
| [Benchmarks](docs/benchmarks.md) | the polling tax, four harnesses on one model, and the three-arm harness experiment |

**Why, and what is not solved**

| doc | what it covers |
|---|---|
| [Audit](docs/audit.md) | the hash-chained ledger and exec record: what they prove, and what they do not |
| [Honest limitations](docs/limitations.md) | what is not solved, and the measurement that shows it |
| [Roadmap](docs/roadmap.md) | what happened, release by release; what is next; what is refused |

**Working on it**

| doc | what it covers |
|---|---|
| [AGENTS.md](AGENTS.md) | the map an agent reads first: layout, build commands, invariants, where tests and docs go |
| [Development](docs/development.md) | the build loop, the toolchains, and the repository layout |
| [MoonBit ecosystem](docs/moonbit-ecosystem.md) | survey snapshot 2026-12-19: what the ecosystem offers, what Limes already takes from it, which components a community package could replace, and which are boundaries |
| [Console on kiri](docs/kiri-console-deploy.md) | building the UI and the MoonBit console image, importing into a local k3s, and the single-node session-storage caveat |
| [ADRs](docs/adr/) | kernel boundary, Rust host, credential gateway, execution boundary, security posture, console control plane, tools/verification, harness selection, sandbox split, MoonBit console, single-operator console, Kiri socket, MCP gateway, tool artifacts/toolhost, lightweight gateway, console-owned provider management, toolhost lifecycle, OCI distribution, durable journal, lease/reaper, MoonBit-first language policy, session-reader contract, candidate-recorded goldens, durable facts from mainstream engines, streaming observations (deferred on upstream readiness, then implemented), Wasm workloads deferred for a mature OSS runtime, Wasm tools closed loop with no typed `tools` import, containerized console and socket launcher, session file I/O (sources, workspace, artifacts; accepted 2026-12-21; P0 shipped, P0.1 host-owned file facts + explicit shell consent, P1a human files on `/human/files` + model-declared `outputs/artifacts.json` + schema v2, P1b Git repository sources + Projects + patch export + push + schema v3, and P2 host bridge shipped in v0.20.0 per ADR 0034; P3 connectors and PR/SSH/force/zip future), local host bridge (P2, accepted 2026-12-22; loopback protocol, native picker, snapshot skip/secret rules + SHA-256, save plan/atomic write + overwrite/changed-since-snapshot confirmation, in-memory grants, no DB/audit change; local-only, no live sync/mounts/arbitrary path/K8s bridge), SQLite WAL as the structured store: per-trust-domain DBs (Phase 1 `console.db` accepted/shipped 2026-12-21, schema v2 from P1a, v3 from P1b and v4 from Phase 1 tool sedimentation; Phase 2 `session.db`/`usage.db` and Phase 3 Postgres/multi-node pending), model-proposed tool sedimentation Phase 1 (accepted 2026-12-22; `limes_control`/`tool.propose`, capability grants, toolhost `--tools-dir`, DB v4; no typed `tools` import, no auto-capture/deopt/executor routing/workspace tools) |

**Historical**

| doc | what it covers |
|---|---|
| [Positioning](docs/positioning.md) | the four-layer competition map from the v0.17 era |
| [Renaming to Limes](docs/rename.md) | why the name, the pre-rename identifier mapping, and how to migrate a deployment |

## Licence

Apache-2.0. `NOTICE` carries the attribution and the bundled third-party licences; the
project's patent grant comes with the licence, which is why it was chosen over MIT.

One vendored component keeps its own copy: `kernel/async-core/` is MoonBit's async runtime,
Apache-2.0, and keeps its own licence and per-file headers ([why](kernel/async-core/README.md)).
The component embeds that runtime; the host embeds wasmtime, Apache-2.0 with the LLVM
exception. Both are compatible with the project licence, and both notices are in `NOTICE`.
