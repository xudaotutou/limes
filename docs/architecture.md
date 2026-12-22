# Architecture and contract

## Architecture

```
[ host machine ]
  └── Podman rootless, hardened (uid 1000, no daemon, cap-drop ALL)  ← boundary 1: OS
        │   namespaces / cgroups / read-only rootfs / filesystem / network
        │
        ├── agent container ────────────────────────────────────────────────────────
        │     │   image: limes:dev (shipped) or limes:toolbox (jj, ADR 0007)
        │     ├── limes (Rust, static musl, 13.0 MB)          ← boundary 2: system host
        │     │     embeds wasmtime 51; supplies capabilities, makes no decisions
        │     │     one root session per process; a session tree lives in it
        │     │     several tasks are several deployments (agent + optional sandbox)
        │     │     holds: processes, disk, sockets, budget — and no credential
        │     │     each `bash -lc` runs in its own user+PID namespace (ADR 0004)
        │     │
        │     ├── limes-agent.component.wasm (MoonBit, 200 KB) ← boundary 3: logic host
        │     │     the `minimal` harness: one warm instance per session, the agent brain
        │     ├── limes-harness-plan.component.wasm (MoonBit, 201 KB)
        │     ├── limes-harness-code/verify/research/code-moonbit.component.wasm
        │           the `plan` harness: the same loop with a different policy
        │           import  work      (execute, execute-until, execute-many, execute-stream: async;
        │                              spawn, poll, wait, cancel, all: async)
        │                   control   (recv: async, the human's channel)
        │                   memory    (read, write: sync)
        │                   llm       (complete: async)
        │                   state     (settings, usage: sync)
        │           export  run(task), prompt, version          (all async)
        │           ↑ the whole agent loop lives in this layer
        │
        └── gateway container, same network namespace as the agent ← boundary 4: credential
              limes-llm-gateway (MoonBit, native; dynamic musl in the image, ~1.7 MB,
                                 dlopens libssl.so.3; host/test build is dynamic glibc)
              injects a console provider lease (or the legacy key path); answers on
              127.0.0.1:18990 and forwards to the provider
              never runs a command or reads the transcript/workspace; where a deployment
              mounts anything it is the usage-ledger directory at /audit (local launches,
              Compose, K8s) or a legacy read-only key file (the hardened run.sh)
```

Each layer does only what the others cannot:

| layer | only job | does not |
|---|---|---|
| container | keep damage inside | reason, schedule, decide |
| `limes` | run commands, persist the transcript, make HTTP calls, meter spend, set ceilings | parse model text, choose strategy, choose what to remember, schedule a fleet, hold the credential |
| MoonBit component | loop, decide, remember, choose deadlines, fan commands out | spawn processes, open sockets, touch the disk |
| gateway | inject the leased provider/MCP credential, add the auth header, forward one request, append its usage ledger | run a command, read the transcript/workspace, decide what a command may do, retry |

Everything a component cannot do is a typed import; everything the model should decide is
inside the component. That is the whole design in one sentence.

What is separated, and what is not: the guest cannot open a socket, spawn a process or read
the key (the WIT boundary enforces that), and each command now runs in its own user+PID
namespace so it cannot see or signal `limes` (ADR 0004, revision v0.15). The filesystem and
the network are still shared with the command — that is the container-level question ADR 0004
leaves open, and [ADR 0009](adr/0009-execution-sandbox-split.md) (provider-based since its
2026-12-13 update) is the answer: the executor moves to a sandbox container/Pod, or to a
provider's sandbox, below.

### Command isolation

A command is an ordinary process, so the WIT boundary says nothing about it: `bash -lc` can do
whatever the container permits. What it can no longer do is see or signal the runtime. Each
command is wrapped in its own user+PID namespace with the busybox applet the image already
carries (`busybox unshare -U -p -f --mount-proc`):

| property | result |
|---|---|
| visibility | `ps` shows only the command; `kill -0 <limes pid>` → `No such process` |
| cost | +1.38 ms per command (300 × `bash -lc "echo hi"`: 6.85 → 8.23 ms) |
| ownership | files still land as uid 1000; inside the namespace `id` reports `nobody` (unmapped) |
| deadline | unchanged: the wrapper is the group leader, so the group kill reaches everything, and the namespace's init dies with the command |
| fallback | a host that forbids nested namespaces degrades to the shared namespace; `limes doctor` prints `commands: own PID namespace` or `shared PID namespace`, and `LIMES_ISOLATE_COMMANDS=0` forces the old behaviour |

The subreaper sweep stays for the fallback path (a `setsid` escapee is reclaimed there), and
its tests run with isolation forced off so both mechanisms keep their coverage.

What this deliberately does **not** separate: the filesystem (same uid, same session
directory) and the network. Those remain the container-level question in ADR 0004.

### Local sandbox mode (bubblewrap)

The optional local sandbox narrows those two without adding a container, a daemon or a second
image role. `LIMES_LOCAL_SANDBOX` selects it per run:

| value | behaviour |
|---|---|
| `none` (default) | the wrapper above and nothing more |
| `bwrap` | each command runs under `bwrap` with a minimal read-only root (the toolchain, `/etc`), the workdir and `<session>/memory` writable, and the session root not mounted at all |
| `auto` (recommended) | `bwrap` when the probes pass, `none` otherwise; `limes doctor` says which and why |

The session root deliberately stays out of the command's view: `meta.json`, `exec.jsonl` and
the human's directory are not bound, while `<session>/memory` is, so `$LIMES_TRANSCRIPT`
keeps its absolute path and a command can still edit the transcript with `jq`/`sed` — a
behaviour kept by decision, not an accident. The network is a separate switch:
`LIMES_LOCAL_SANDBOX_NET=share` (default) keeps the host namespace, so egress works and the
gateway on loopback stays reachable exactly as before; `isolate` puts the command in a fresh
network namespace with only loopback, which cuts egress *and* the gateway together. There is
no mode that keeps one and drops the other without an egress proxy, and this release does not
ship one. `LIMES_BWRAP` names the binary (the image installs Alpine's `bubblewrap`, about 72 KB);
`nsjail` is not implemented — it is a heavier, self-built option for the seccomp/cgroup tier.

What this changes is the blast radius, not the trust boundary: it is still a process on the
host's kernel, with no cgroup limits and no syscall filter, and nested user/PID-namespace
restrictions apply inside a container (the host probes them, omits what is unavailable and
reports it). Production isolation remains a remote provider or the sandbox boundary below;
the OpenSandbox profile is mock-tested only and its real integration is deferred for now
(2026-12-20), so the active execution-sandbox path is the local bwrap mode and the active Wasm
work is the tool plane. In-house Wasm workloads are deferred for a mature open-source runtime
([ADR 0028](adr/0028-wasm-workloads-deferred-adopt-oss.md), [wasm-provider.md](wasm-provider.md)).
The local mode is single-host, offline defense in depth, and [limitations](limitations.md)
lists its exact gaps.

### The sandbox boundary (ADR 0009: provider-based, Phase A)

The diagram above is today's default shape (Tier 0), and its container *is* the execution
boundary: a command shares the agent's filesystem, network namespace and uid, which is why it
can reach the gateway on loopback, read sibling sessions, rewrite `exec.jsonl` and write
`stop`. [ADR 0009](adr/0009-execution-sandbox-split.md) decided to move the executor one
boundary out and to describe every deployment by the Tier it reaches; its 2026-12-13 revision
and update made the remote half a **provider** rather than an in-repo daemon:

| Tier | shape | sandbox | kernel boundary |
|---|---|---|---|
| 0 | one container (default today) | same container as `limes` | shared |
| 1 | podman / Docker Compose / Kiri, single host | provider sandbox container on its own network (OpenSandbox Docker runtime + `execd`) | shared (optional host `runsc`, not promised) |
| 2 | K3s, no RuntimeClass | provider sandbox Pod (OpenSandbox Kubernetes runtime, agent-sandbox workload provider) reached over the Pod network | shared |
| 3 | K3s + `RuntimeClass: gvisor` or `kata` | provider sandbox Pod with its own syscall/kernel boundary | **separate** |

**The provider boundary.** The host does not implement remote isolation, lifecycle or process
supervision; it talks to a **`SandboxProvider`/`SandboxSession` SPI** in
`crates/host/src/sandbox.rs` (capability declarations plus mock backends for conformance), and
`HostState` still holds one `Arc<dyn Sandbox>` per session, so picking a backend touches no
host or WIT change. `crates/host/src/sandbox_opensandbox.rs` is the first provider: the
OpenSandbox lifecycle API (`POST /v1/sandboxes`, poll until `Running`, `DELETE`) and the
injected `execd` data plane (foreground SSE, background commands, log cursor, `interrupt`),
configured from `OPENSANDBOX_*` and selected with `LIMES_SANDBOX=opensandbox`, or with `auto`,
which uses it only when `OPENSANDBOX_ENDPOINT` is set. A configured but unreachable provider
fails the run — there is no silent downgrade to `local`. `deploy/opensandbox/` holds the
single-host Compose profile and the Kubernetes profile (agent-sandbox workload provider, PVC
notes, NetworkPolicy, `RuntimeClass`); `scripts/opensandbox-poc.sh` is the target-machine PoC.

**Priority (2026-12-20).** Real OpenSandbox integration is deferred for now: the SPI, the
client and its mock conformance tests stay in the tree, and the active execution-sandbox focus
is the local sandbox; the active Wasm work is the tool plane closed loop (ADR 0028). Status is deliberately narrow: the client is covered
by mock-server conformance tests only, no real OpenSandbox server has been exercised from this
tree, and no gate has passed. **G1** is
the single-host PoC (create/exec/volumes/network), **G2** the target-machine bwrap probes,
**G3** K3s + gVisor/Kata + PVC. PVC/named-volume mode for the provider's workspace and
`memory/` volumes is implemented in the client and wired into `deploy/opensandbox/` (host
mode remains the default for Docker); the **task-log contract** (`Task.at` is an `execd` URL
today, not a path a command can read) is still open, and no real OpenSandbox server or K3s
cluster has run this profile yet, so the K8s transcript-sharing claim still needs its PoC. The
old in-repo `sandboxd`/UDS backend was **removed** with its Compose profile, smoke script and
`tests/sandbox_*` suites; `LIMES_SANDBOX` accepts only `local`, `auto` and `opensandbox`, and
`uds`/`tcp` are startup errors. The local lightweight form is the bwrap mode above; `nsjail`
is explicitly not pursued.

The provider executes **OCI images and commands**. Wasm workloads are **deferred** — not
implemented and not planned in-house (ADR 0028): when a concrete need appears, a mature
open-source runtime is adopted behind the same boundaries (the `work`/`SandboxProvider` axis
and/or its own container). The reference design, security rule and adoption checklist are in
[Wasm workloads](wasm-provider.md); the agent-loop component remains a separate layer. A Wasm
workload must never reuse the host's five-import linker. The runtime choice (2026-12-19):
`wasmtime` — embedded in the host for the loop, a **separate** runtime for tools (and, when
adopted, Wasm workloads); the consumer path is Kiri/Docker containers (no K3s) + `bwrap` inside
the agent container + that separate runtime in its own container (own network namespace; a
standalone host process only as the no-container fallback).
The loop and the WIT contract do not change shape: the host keeps serving `work`, and only
its implementation moves behind the `Sandbox` trait (`LocalSandbox` keeps today's
behaviour and stays as the Tier 0 fallback). The agent side keeps `limes`, the component, the
session directory and the gateway sidecar; the sandbox side has the provider's container/Pod,
the toolchain and the workspace, and **no `limes`, no key, no session metadata, no human
directory, no `stop` file**. One small `memory/` directory is shared so a command can still
edit the transcript with `sed`/`jq`: the transcript's shell-edit behaviour is kept by decision.
The transcript has already moved to `<session>/memory/transcript.json` (the pre-M2
`<session>/transcript.json` is kept as a symlink for older readers), so the deployment mounts
**that directory** — `session_memory:/state/sessions/<id>/memory` in Compose, a `memory`
volume on both Pods on K3s — never the file, because `memory.write` replaces it with
tmp+rename. Egress stays open by default — the gain is that the gateway, the session root and
the human's surface are structurally unreachable, not that the network is closed.

`limes doctor` prints the backend it actually reached — `sandbox: <backend> (reachable: …)`
plus a `local-sandbox:` line naming the bwrap probes — and the
decision's target readout (`runtimeclass`, `memory_volume`, `tier=0|1|2|3`) is not implemented
yet: a Tier 3 claim must come from evidence on the target node, not from running Kubernetes.
The shipped defaults are `LIMES_SANDBOX=local` and `LIMES_LOCAL_SANDBOX=none`, and
[limitations](limitations.md) carries the status of every gap.

### The meter

`state.usage()` reports what the run has really spent — input, output and cached tokens,
and micro-dollars — exactly as the provider reported it. When a provider omits `usage`, the
host estimates at the conventional 4 bytes per token so the ceiling stays enforceable. The
guest reads those numbers and decides what to do; the host sets only a ceiling
(`state.settings().max-cost-micros`, from `LIMES_MAX_COST`) and refuses to buy another call
once it is reached. Prices come from `LIMES_PRICE_IN` / `LIMES_PRICE_OUT` / `LIMES_PRICE_CACHED` (USD
per 1M tokens), which makes micro-dollars exactly `tokens × price`.

```bash
# a run that stops itself at half a millidollar of real, reported usage
LIMES_PRICE_IN=0.15 LIMES_PRICE_OUT=0.60 LIMES_MAX_COST=0.0005 \
  limes run "inspect this repository"
```

### The model layer

One WIT call (`llm.complete(messages) -> string`) hides everything the providers do
differently. The host has two request shapes — OpenAI Chat Completions and Anthropic
Messages — chosen by `LIMES_API_STYLE=auto|openai|anthropic` (auto: an `anthropic` in the
base URL means Messages). Everything else is normalisation:

| what the provider varies | what the host does |
|---|---|
| `content` is a string, a block array, or `null` with `reasoning_content` | extracts the text from any of them |
| `finish_reason: length` / `stop_reason: max_tokens` | reports a **truncated** reply, and the guest tells the model to answer shorter instead of failing the run |
| `tool_calls` / `tool_use` | reports **tool-call**, and the guest tells the model this runtime takes one JSON object |
| `content_filter` / `refusal` | reports the refusal with the provider's reason |
| usage named `prompt/completion` or `input/output`, cache fields, a gateway-reported `cost` | one usage record; a reported cost is trusted over the price table |
| `system` inside `messages` vs. a top-level field | moved to the top level for Anthropic, where `max_tokens` is also required |
| HTTP 429/5xx/connect errors | retried with exponential backoff, honouring `Retry-After` (`LIMES_LLM_RETRIES`, default 3) |
| HTTP 400 saying the context is too long | a typed `context-overflow`: the guest trims its memory and retries once |

Errors reach the guest with a stable prefix — `rate-limit`, `auth`, `model-not-found`,
`context-overflow`, `bad-request`, `upstream`, `network`, `protocol` — so it can react
instead of guessing from a status code.

The context window comes from the endpoint, not from a table compiled into the binary:
`limes models` lists what the endpoint offers (id, context, price per 1M) and the budget
uses the configured model's own `context_length`. A gateway that reports the cost of a call
is believed over `LIMES_PRICE_*`.

**LLM provider management is a console responsibility.** The console owns the provider
registry (`LIMES_PROVIDER_CONFIG_FILE`), its credential files (`LIMES_PROVIDER_SECRETS_DIR`),
and the per-session provider choice. A session gateway started in lease mode carries no
provider key: it asks the console-internal `/internal/provider/lease` endpoint with its
session id, receives one provider's base URL, wire style and credential, injects that into the
upstream request, and keeps the value only in memory. A missing console or an empty/refused
lease is a 503, never a fallback to a gateway environment key. The legacy
`LIMES_API_KEY`/`LIMES_GATEWAY_KEY_FILE` path remains only for deployments that have not
opted into console leasing.

### One runtime, and why

There used to be a second driver: a POSIX `sh` script that drove a pure kernel component
with stock `wasmtime`. It has been removed, and the reasons are worth stating because they
are the design:

- **Two runtimes meant two semantics.** Budget, resume, and error handling had to be kept
  in step by hand; the shell version used a `mkdir` lock that could leave a stale lock
  behind when it crashed.
- **Its commands were a scheduler wearing a command name.** `fleet --tasks --parallel`
  decided how many sessions to run at once. That decision belongs to the operator (start
  more containers) — or, inside one task, to the model — not to a CLI flag.
- **The kernel component's logic was already inside the agent component.** Both are built
  from `kernel/src/protocol.mbt`; exporting it separately was a second artifact for no
  second capability.

The pure kernel component still exists as a **test fixture**
(`build/fixtures/limes-kernel.component.wasm`): it is how the project keeps a working
example of "MoonBit produces a component with zero imports that stock wasmtime can run",
which is the measurement ADR 0001 rests on. It is not in the image.

## Where things run: the console container and the launcher seam

The diagram above is the runtime boundary; the **control plane** is a separate container in
every deployment shape ([ADR 0030](adr/0030-containerized-console-and-socket-launcher.md)).
There is no host-native console server: the host supplies a container runtime or a cluster,
the volumes, the launcher API and the MCP/toolhost network, and the `limes-console serve`
process lives in the `limes-console:dev` container.

| where | what runs / lives | does not |
|---|---|---|
| host machine | container runtime daemon (Docker, Podman or Kiri), the host entry (`limes-console setup`/`start`/`down`/`bridge` on Linux, `tools/limes-launcher up`/`down`/`status`/`bridge` on Windows/Kiri), the **local-only host bridge** (P2) and its `host-bridge.json` state file, state home (`$LIMES_HOME`), config dir (`provider.key`, registry, secrets), the runtime socket | run the console server, an agent or a gateway; `start` is a bootstrap, not a server. The bridge runs host-side, reaches only the person-picked folder, and never reads `console.db` or holds the console/provider token |
| console container | `limes-console serve` + static UI, on `limes-console-net` as `limes-console`; `/state` read-write, `/config` read-only, `/run/runtime.sock` read-only; reaches the toolhost on the private network; owns the control-plane store `console.db` (SQLite WAL, schema v4: launches, audit, file-facts metadata, tools/builds/grants/control events) through `console/db`, the file store under `/state` (upload staging, `files/<session>/` snapshot blobs, `tools/candidates/` + `tools/active/`) through `console/launcher`, and the MCP catalogs (`mcp/catalog.json`, per-session `mcp/catalogs/<session>.json`) | run commands, read a session's transcript as model memory, hold the agent's key, **call the host bridge, spawn a process, mount a host folder or learn a host folder path** (P2: the browser talks to the bridge; the console only advertises the URL/token via authenticated `GET /api/host`); it owns the provider registry and leases one provider to a gateway |
| session agent container/Pod | `limes` + the agent component + the model's commands; no provider key | read the console's `/config`, the gateway's lease, or the usage ledger |
| session gateway container (same network namespace as the agent) | `limes-llm-gateway`; leases the provider/MCP credential from the console (`http://limes-console:18991` on the socket path); writes only its usage ledger (`/audit`) | run a command or read the transcript/workspace |
| operator-managed toolhost (optional) | `limes-toolhost:dev` on `limes-console-net`; manual mode (`serve <manifest...>`) serves artifacts at `/mcp`; directory mode (`serve --tools-dir <home>/tools/active`) serves the console-materialized active set at `/mcp/<name>` and hot-reloads. It pre-provisioned once by the operator; reads only that directory | hold a key, compiler or DB; read/write `console.db`; be published on a public interface |
| Kubernetes | `limes-console:dev` as a Deployment (`LIMES_LAUNCHER=k8s`), one Pod per session (agent + gateway), the toolhost as a separate Service/Pod (`deploy/toolhost-k8s.example.yaml` optional; mounts the console state PVC read-only for `--tools-dir`), console Service as the internal lease URL; with `LIMES_LAUNCHER_STATE_PVC` the console and Pods share the session-storage claim (`/state/workspaces` + `/state/ephemeral`; Pod `/work` from `subPath: workspaces/<session>`); `console.db`, snapshot blobs, `tools/` and catalogs stay on the console's own `limes-console-state` PVC, not the shared claim | run the console on a node's host process; without the claim, file sources are off; the DB and the toolhost's RWO mount are single-node/single-replica in Phase 1; **no host bridge** (`host_bridge: null`) and no local folder picker |
| legacy host-CLI launcher | `serve` with `LIMES_LAUNCHER=local\|kiri\|docker\|podman`: the console process launches containers through the runtime CLI on the host | be a deployment shape; kept for compatibility and tests |

**The launcher seam** is "create session containers/Pods through an API". A single host uses
the **socket launcher** (`LIMES_LAUNCHER=socket`; `kiri-socket` remains an alias): the Docker
Engine API over a Unix socket (`LIMES_LAUNCHER_SOCKET`, default `/var/run/docker.sock`) with
`LIMES_LAUNCHER_PROFILE=kiri|docker|podman`. It is not Kiri-specific; Podman adds
`UsernsMode: keep-id` and SELinux `:z` is profile-based. It creates the agent container first
and the gateway with `NetworkMode: container:<agent>`, both on `limes-console-net`, and
derives state/workspace/human/audit bind sources from `LIMES_LAUNCHER_HOST_HOME`. A cluster
uses the **Kubernetes launcher** (`LIMES_LAUNCHER=k8s`) and Pods. Session records, launch
records, labels, the console API and the gateway lease are the same on both; only the API the
console calls changes.

### Soft stop by launcher

The human's brake is a signal, not a file: `SIGUSR1` makes the host kill the in-flight
command's process group and return exit 130. How that signal reaches `limes` depends on the
launcher:

| launcher | how `POST /api/sessions/{id}/stop` works | `stop_command` capability |
|---|---|---|
| **socket** (single host: Docker, Podman, Kiri) | the agent container runs `limes` as PID 1 (the entrypoint `exec`s it and socket launches pass no `LIMES_DONE_FILE`); the launcher sends `POST /containers/<agent>/kill?signal=SIGUSR1` through the Engine API | true for a running session with a local dir |
| **legacy local host-CLI** (`local`/`kiri`/`docker`/`podman`) | the console and host share a PID namespace; the console checks `host.pid` and sends `SIGUSR1` | true for a running session with a local dir |
| **Kubernetes** (`k8s`) | 501 — a Pod is its own PID namespace; the UI uses the destructive delete (removes the Pod, keeps the record) | false |

`limes stop` on the CLI still uses `host.pid` + `SIGUSR1` and therefore needs a shared PID
namespace (a host run, or `deploy/container/run.sh`); see
[operations](operations.md#watching-and-steering-a-run). The socket path restores soft stop
for single-host console sessions without changing the signal contract; only K8s remains 501.

## Session files: sources, workspace, artifacts

A session can be given uploaded files, one Git repository or a Project, receive human files,
and deliver results on the same copy-on-write model the runtime already uses
([ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md)). The objects under the
session state root, plus the console-side Projects and Git token:

| object | where | written by | read by |
|---|---|---|---|
| **Sources (uploads)** | `<home>/workspaces/<session>/sources/<relpath>` (read-only seed); metadata rows in host-owned `<home>/console.db` (`file_sessions`, `sources`) | console `launcher` workspace helper + `console/db`, once before launch; never the agent | the agent through shell (`/work/sources/…`); the console read-only |
| **Sources (Git repo, P1b)** | seed root `<home>/workspaces/<session>/` including `.git`; one row in `sources` (`kind="git"`, `url`, `ref?`, resolved 40-hex `commit`, `path=""`, `bytes=0`, `sha256=""`); `file_sessions.mode="repo"` | `console/launcher/git.mbt` + `console/db`, once before launch; never the agent | the agent through shell in `/work` (`.git` copied to the work copy, excluded from `workspace.diff`); the console read-only |
| **Projects (P1b)** | `projects` rows in `console.db` (`id`, `name`, `repo_url`, `ref`, `instructions`, timestamps); `project_id` in the launch record; `project.md` at `<home>/human/<session>/project.md` | the person via `/api/projects`; the launcher writes `project.md` (operator-authored) for a project session; never the model | the console read-only; the agent reads `/human/project.md` read-only through shell if it chooses (on K8s only when the human claim is shared); never injected into the prompt |
| **Workspace** | `<home>/ephemeral/<session>/work` + `workspace.diff` | the host (`limes`) and, through it, the agent | the console read-only (bounded tree, preview, download) |
| **Human files** (P1a) | bytes on the human channel at `<home>/human/<session>/files/<relpath>` (host-owned; dirs `0755`, files `0644` so a different-uid agent can read them; mounted read-only at `/human` in the agent, `/human/files/…`; not private/secret); metadata rows in host-owned `<home>/console.db` (`human_files`) | the console (`console/launcher` + `console/db`) on `POST /api/sessions/{id}/human-files`, for a running session; never the model | the agent through shell (`/human/files/…`); the console read-only (list) |
| **Artifacts** | metadata rows in host-owned `<home>/console.db` (`artifacts`, `from` ∈ `outputs`/`pinned`/`declared`); snapshot bytes in host-owned `<home>/files/<session>/artifacts/<artifact-id>/<relpath>` | console `launcher` workspace helper + `console/db`, copying from the work copy/seed; `declared` entries come from the model-written `outputs/artifacts.json` manifest (model-authored input, host-owned snapshot) | the console read-only (list, preview, download) |

**Host file facts are host-owned; human files are a separate data class.** The metadata lives
in `console.db` (`file_sessions`, `sources`, `human_files`, `artifacts`, `projects`) and the
snapshot bytes under `<home>/files/<session>/artifacts/`; neither is in the agent-writable
session record. A repo session's repository (including `.git`) is the seed under
`workspaces/<session>/`, on the shared session-records claim on K8s (like upload seeds), not on
the console PVC; the `sources` Git row records only URL/ref/commit, never a token. On
the local socket path the agent's `/state` bind is read-only — it can read them but not modify
them; on Kubernetes both stay on the console's own `/state` PVC (`limes-console-state`) and are
not on the shared claim the session Pod mounts, so the Pod does not see them. **Human-file
bytes** are on the human channel at `<home>/human/<session>/files/<relpath>`, mounted read-only
at `/human` in the agent (local/socket/K8s) and on K8s stored on the human claim
(`limes-human-channels`), not the console PVC; the `human_files` rows remain in `console.db`.
The console resolves the session first (its `sessions/<id>` directory or a launch row in
`console.db`) before serving file routes; the facts are not a standalone store, and
snapshotting `outputs/` also requires the `sessions/<id>` directory. Legacy
`files/<session>/{sources,artifacts}.json` are imported once and renamed `.imported`.

**Materialize before launch.** `POST /api/sessions` carries uploads
(`sources: [{"kind":"upload","upload_id":"…"}]`), **one** Git source
(`{"kind":"git","url":"…","ref":"…"?}`), or `project_id`; one source mode only (uploads + Git, or
project + sources, is 400). The server handler resolves the session id and materializes the
seed plus the source rows in `console.db` **before** it calls `launcher.start`, so no container
or Pod ever sees a half-written seed. Uploads copy into `workspaces/<session>/sources/…`; a
repository (or a project's repo/ref) is cloned by the launcher into
`workspaces/<session>/` with git (120 s timeout, resolved 40-hex commit, 128 MiB seed cap
including `.git`), and a project's non-empty instructions are written to
`human/<session>/project.md` (`0644`/`0755`, read-only at `/human/project.md`; on K8s the Pod
sees it only when the human claim is shared); on a
materialize/clone failure the seed/row/`project.md` are rolled back and no container starts. On
success consumed staging is deleted and `attach` is audited; on launch failure the seed and DB
rows are rolled back (uploads keep staging for retry). `launcher.start` then continues unchanged: it copies the read-only seed into
`ephemeral/<session>/work` and mounts the seed read-only at `/work`. The same `workspace.diff`
the runtime writes is what the console shows as the diff.

**Mid-session human files (P1a) are not sources.** They do not materialize a seed, write a
`sources` row, restart the session or change the workspace copy. `POST
/api/sessions/{id}/human-files` (after the two-step upload) requires a running session, loads
the completed staging upload, writes `<human>/files/<relpath>` on the human channel (dirs
`0755`, files `0644` so the agent can read them even when the root bootstrap runs it as a
different uid; a pre-existing human-directory mode is preserved; unlike the `0600` DB/upload
staging these are not secret), inserts the `human_files` row (`hf_<24 hex>`) and consumes
staging; same name → 409, shared source limits apply, and attaching sends no message. The
agent reads `/human/files/…` through shell only, with the channel mounted read-only; the model
cannot add/overwrite/delete human files or sources.

**Model-declared artifacts are a manifest, not a tool.** The model may write the optional
`outputs/artifacts.json` in the workspace copy (`{"version":1,"artifacts":[{"path":"…","title":"…"}]}`);
a snapshot treats valid declarations as `from: "declared"` (replacing the convention
`from: "outputs"` row for a declared path under `outputs/`), skips malformed/missing/symlink/
outside/duplicate entries tolerantly, caps the manifest at 256 KiB and entries at
`LIMES_MAX_ARTIFACTS`, and excludes the manifest itself from artifacts. This realizes the
optional `record_artifact` without an MCP tool or new binary — the toolhost has no workspace
mount; a call form remains future. The manifest is model-authored input; the console treats it
as data, never as instructions, and the snapshot rows/bytes remain host-owned facts.

**Repository sources, Projects, patch and push (P1b).** `git` is a **console control-plane
dependency** in `console/launcher/git.mbt` — not a model tool, not a Wasm tool, not a guest
import; the host, WIT, gateway and toolhost are unchanged. The token is console-side only:
resolved from `LIMES_GIT_TOKEN` → `LIMES_GIT_TOKEN_FILE` → sibling `git.token` of
`LIMES_PROVIDER_KEY_FILE` (config-dir `git.token` locally) → anonymous, with
`LIMES_GIT_USERNAME` default `x-access-token`; it enters only the `git` child env (never argv,
logs, DB, sources, launch records, gateway or agent env), errors/stderr are redacted, and
`LIMES_GIT_TOKEN[_FILE]` are filtered out of every session child env. URLs are
`https`/`http`/`file` only (no SSH, no userinfo); refs are branch/tag (shallow) or 7–40 hex
commit (full clone). **Projects** are operator-authored rows in `console.db`; a project session
clones the project's repo/ref into its own seed and writes `project.md` under
`<home>/human/<session>/` (on the human claim when configured); `project_id` lives in the
launch record, not as a DB FK, so deleting a project leaves existing sessions untouched.
**Export** is `GET /api/sessions/{id}/export/patch` (the `workspace.diff` attachment; 404 only
before the host writes it, 200 with an empty attachment when a finished session has no
changes); **push** is a person action (`POST /api/sessions/{id}/push`) that commits staged
changes in the disposable work copy and pushes `HEAD:refs/heads/<branch>` (default
`limes/<session>`) without force, with the same token/env/redaction rules and a 120 s timeout;
the seed, diff and source row are unchanged. No PR creation, `gh`, force push, SSH or model
push exists.

**Local host bridge (P2): browser-orchestrated and host-owned, not a mount.** The local host
entries ([ADR 0034](adr/0034-local-host-bridge.md); Linux `console/src` `bridge`/`start`/`down`,
Windows `tools/limes-launcher` `bridge` child and `up`/`down`) run a small loopback HTTP bridge
that the **browser calls directly** with a bearer token handed to it only by authenticated
`GET /api/host`. The console server stays read-only and spawn-free: it never calls the bridge,
never opens a host folder and never learns a folder path; it only reports
`host_bridge: {"url","token"} | null` (the token lives in the console container env and the
page's memory, never in `/api/health`, `/api/tools`, DB, audit, logs, URLs or session env).
The bridge never needs the console token or provider key, reads no `console.db` and writes
only the files the person selected into the folder the person picked; its grants are in
memory (max 64, oldest evicted) and `<home>/host-bridge.json` (`0600`) holds only
`{pid,url,origins,started_at}`, written by the host entry and removed by `down` (the Windows
bridge is a detached Node child because `up` returns after `/api/health`). **Open a folder…**
walks the picked folder with the deterministic skip/secret rules (VCS/build dirs, symlinks,
non-regular/unreadable entries and secret patterns are skipped; no override), hashes each
file, shows the summary and requires confirmation, then streams each file through the existing
`POST /api/uploads`/`PUT …/content` staging path so the session is created with ordinary
sources under `sources/`; **Save to folder…** fetches chosen artifacts/changed files through
the existing console download routes, asks the bridge for a `plan` (overwrites and
changed-since-snapshot facts), requires explicit confirmation and writes atomically into the
picked destination with relative paths preserved and symlink/traversal checks. Snapshot reads
re-verify SHA-256 and return `409` if the host file changed. There are **no host mounts, no
live sync, no mid-session source changes and no arbitrary path from the browser**, and no
grant, folder path or destination is persisted; K8s/remote consoles have no bridge and keep
`host_bridge: null`. The bridge's writes into the host folder are not console audit rows;
snapshot uploads use the existing `attach` audit on create and artifact fetches use the
existing `artifact_download` audit. See [local-first](local-first.md#the-local-host-bridge-p2-open-a-folder--save-to-folder)
and [operations](operations.md#local-host-bridge).

**Writes stay behind the console's store modules; the server writes no files and no
launch/file-fact rows.** The file store is `console/launcher/files.mbt` with `human_files.mbt`,
`artifact_manifest.mbt` and `git.mbt` in the launcher package; the structured control-plane
store is `console/db` (SQLite WAL, the sixth console package — see the next section). The
server's upload handler streams request bytes into the launcher through `upload_append`;
launch/audit/file-fact/human-file/Git-source writes go through `console/db` from the launcher
and core. The **one server DB write** is `/api/projects` (`console/server/projects.mbt`), which
inserts/updates/deletes project rows through `console/db` and audits through `console/core`;
the server still writes no files, launch records, file facts or human files, and every other
route only reads. The human-file attach is a launcher helper that writes
the human-channel blob and the `human_files` row; the declared-artifact snapshot is the same
launcher snapshot helper reading the model-written manifest. `scripts/check-console-security.sh` allow-lists `console/db` for the legacy
`.imported` renames; with the community SQLite client there is no vendored SQLite C source
to exclude. No other write exception or extra package is added. `console/core` config is unchanged: the `FileLimits` are parsed from
the console process environment in the launcher. Uploads are the one body that bypasses the
64 KiB JSON reader (raw bytes streamed to staging); `POST /api/sessions` still uses the JSON
reader.

**Preview and download security.** The browser is same-origin with the bearer token, so a
preview must never execute uploaded content on the console origin. Inline preview is limited to
UTF-8 text/code/markdown/JSON/YAML/CSV (served `text/plain; charset=utf-8`, escaped by the UI)
and raster images (`png`/`jpeg`/`gif`/`webp`, checked by extension + magic bytes); HTML and SVG
are shown as source text, PDFs and everything else are download-only (415 for an unsupported
preview, 413 over `LIMES_MAX_PREVIEW_BYTES`). Downloads carry `Content-Disposition:
attachment`, `X-Content-Type-Options: nosniff`, and the UI fetches with the bearer header — no
token in URLs. Paths are workspace-relative, normalized, and never follow symlinks; the tree
skips `.git`, `target`, `node_modules`, `_build`, `.mooncakes`, `__pycache__` and `.jj`, and is
bounded by entry count and depth.

**What is unchanged.** The five imports, the guest and WIT, the gateway, the toolhost and the
session readers are untouched: sources are not injected into the model's prompt (Freehand
holds — the console records what was attached and no claim that the model used it), the agent
still works only through `work.execute` (`bash -lc`), and a **file session is a shell session**
(`allow_shell: true`); attaching files never ticks that grant — the person ticks **Run
commands** explicitly and Create is blocked with a hint until they do (P0.1). A tool-first
session cannot read sources or `/human/files/…` through the five imports (no file read) and a
create with sources is refused; human files are only reachable by a shell session. The
launcher's grant records `fsRead: true` and `fsWrite = allow_shell`
([ADR 0017](adr/0017-tool-artifacts-and-toolhost.md) update). There is no host mount and no
live folder sync; P2's local host bridge (above) copies a person-picked folder in as uploads
and writes chosen files out on an explicit save, never as a mount. `GET /api/host` reports
`host_bridge: {"url","token"} | null` (it covers sources, artifacts and human files).

**Kubernetes.** A console Pod and a session Pod see different volumes unless they share the
session-storage claim. With `LIMES_LAUNCHER_STATE_PVC` set, the console mounts the claim at
`/state/workspaces` and `/state/ephemeral` (plus its existing `/state/sessions`), and the session
Pod's `workspace` volume is that claim with `/work` from `subPath: workspaces/<session>`
(read-only). **Repo seeds** (including `.git`) live on that same claim, so repository/project
sessions need `LIMES_LAUNCHER_STATE_PVC` like file sources. Human-file attach/messages and
project instructions use the separate **human claim** (`limes-human-channels`,
`LIMES_LAUNCHER_HUMAN_PVC`), mounted at `/state/human` in the console and read-only at
`/human` (`subPath: <session>`) in the Pod; the bytes stay on that claim (the same `0755`/`0644`
modes let the Pod read them as its own uid; the mount is read-only), while `human_files` rows,
`projects` and Git source rows are in `console.db` on the console's own PVC. Without the shared
human claim, messages and human-file attach are unavailable (501 when the launch record's
`human_claim` is missing/mismatched), while a project session still starts and writes
`project.md` under `<home>/human/` on the console state root — the Pod cannot see it (no
separate refusal; instructions are silently not delivered). The console image
carries `git`; clone/push run in the console container and need egress to the Git remote
(HTTPS/HTTP; `file://` for local tests); the token comes from a Secret file/env or
`/config/git.token`, never a manifest value or the DB. `console.db` (+`-wal`/`-shm`) and the
snapshot blobs under `$LIMES_HOME/files/<session>/` stay on the console's own `/state` PVC
(`limes-console-state`) and are not shared with the Pod; the DB also needs a local POSIX filesystem for WAL, so it
cannot move to an NFS/RWX claim, and K8s remains single-node for it in Phase 1. Without the
claim the Pod keeps `emptyDir`, `GET /api/host` reports `files: false`, and
uploads, a repository, a project or a create with `sources` are refused with 400 and a clear
message (on K8s without the claim; the legacy local launcher also reports `files: false` and
refuses with 400, while the read-only `none` launcher keeps its 501 for create). Multi-node clusters need an RWX claim; the
shipped single-node overlays use hostPath. The full operator story is
[local-first](local-first.md#files-and-outputs); the decision is
[ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md).


## Storage and trust domains: SQLite WAL plus files

Phase 1 of [ADR 0032](adr/0032-sqlite-wal-control-plane-store.md) gives the console a
structured control-plane store while keeping the session, gateway and byte stores on files.
The split is by **trust domain and writer**, not by convenience:

| domain | where | writer | why there |
|---|---|---|---|
| **console control plane** | `<home>/console.db` (+ `-wal`/`-shm`), SQLite WAL, `0600` | `console/db` via `moonbit-community/sqlite3@0.2.5` (SQLite 3.49.1) — called by `console/server` (project rows, tool/build/grant/control-event rows), `console/core` and `console/launcher`; legacy importer once | launches, `request_id` idempotency, quota/retention inputs, `console_audit`, `file_sessions`/`sources` (Git columns)/`human_files`/`artifacts`/`projects` metadata, and ADR 0033 `tools`/`tool_builds`/`capability_grants`/append-only `control_events`; queries and transactions belong in a DB; no Git token |
| **session record** | `sessions/<id>/` | the session process (`limes`); the agent may write its own record | still files in Phase 1; the model owns its transcript, and two readers (`crates/session`, `console/session`) already share this layout; Phase 2 is `session.db` |
| **gateway ledger** | `audit/usage.jsonl` | the gateway, hash-chained | separate evidence chain outside the agent; Phase 2 is `usage.db` |
| **file blobs / human side / MCP** | `files/<id>/artifacts/`, `uploads/`, `workspaces/` (including a repo seed and `.git`), `ephemeral/`, `human/` (including `human/files/` and `project.md`), `tools/candidates/` + `tools/active/` (tool artifact bytes), MCP registry + catalogs (global and per-session), config/keys (including `git.token`) | console launcher (`files.mbt`/`tools.mbt`) / host / operator / gateway as before; the toolhost reads `tools/active` read-only and never writes it | bytes belong in files; the human channel is written by the console/host and read-only to the agent; MCP is an operator-edited registry merged with DB-backed active tools + `limes_control` into an agent-read derived catalog; secrets (`provider.key`, MCP secrets, `git.token`) are never in a DB or a session |

The **P2 local host bridge** (local hosts only) sits outside these trust domains: its grants
live in bridge memory and `<home>/host-bridge.json` (`0600`) is host-side process state holding
only `{pid,url,origins,started_at}` — no token, folder path, grant or destination; it is not
in `console.db`, audit, a backup domain or the agent's reach, and it never carries a console
token or provider key. It writes only the files the person selected into the folder the person
picked (see [Session files](#session-files-sources-workspace-artifacts)). K8s/remote consoles
never start one.

`console.db` holds: `meta` (migration flags), `launches` (exact `record_json` plus indexed
`ts`/`session`/`request_id`; append-only triggers; `project_id?` in the record), `console_audit`
(append-only, eleven actions), `file_sessions` (`files`/`empty`/`repo`), `sources` (upload rows
or one Git row with `url`/`ref`/`commit`), `projects`, `human_files` and `artifacts`
(`artifacts.from` ∈ `outputs`/`pinned`/`declared`), plus ADR 0033's `tools`, `tool_builds`,
`capability_grants` and append-only `control_events` (six actions, separate from the eleven
`console_audit` actions). `request_id` is not unique because stop copies repeat it; replay
selects the newest row. Schema version is `user_version = 4`: P1a added `human_files` and
widened `artifacts.from` (v1→v2); P1b added nullable Git columns on `sources`, `mode='repo'`
on `file_sessions` and the `projects` table (v2→v3); Phase 1 tool sedimentation adds the four
tool tables with one live name, unique `(name, version)`, one live grant per tool and
scope/session checks (v3→v4). All migrations preserve rows, a fresh DB ends at v4, an older
console refuses a newer DB, and the legacy importer is unchanged (it imports only
`outputs`/`pinned` rows and gives imported sources `NULL` Git columns). Future migrations move
by version.

**WAL and durability.** On every open: `journal_mode=WAL` (verified; a filesystem that refuses
WAL is a clear startup error, never a silent fallback), `synchronous=FULL`,
`foreign_keys=ON`, `busy_timeout=5000`, `wal_autocheckpoint=1000`. WAL needs a **local POSIX
filesystem**: the state root cannot be NFS/SMB/RWX, and on Windows/Kiri it must be a WSL
ext4/Kiri volume, not a DrvFs bind mount. WAL gives concurrent readers with one writer; the
console remains single-replica. On Kubernetes the DB is on the console's own `limes-console-state`
PVC, not the shared session-storage claim, so K8s stays single-node in Phase 1; multi-node/HA
is Phase 3 (Postgres), not a shared WAL file.

**Ownership and write reach.** `console/db` is the sixth console package and the only package
that calls SQLite: it reaches SQLite through `moonbit-community/sqlite3@0.2.5` (Apache-2.0;
vendored SQLite 3.49.1; native+wasm; transitive `moonbitlang/async`, declared 0.22.7 and
resolved 0.22.11), statically linked, and owns the schema, migrations and the one-time legacy
importer; all DB writes go through it. `console/db` has no C files and no hand-written SQLite
bindings; `ffi.mbt` is a thin package-private helper over `@sqlite3` with only two libc
`extern "C"` calls (`chmod` to keep/pre-create `console.db` at `0600`, a no-op on Windows; and
`rename` for the legacy `.imported` markers), plus statement glue (`prepare_next` for nested
SQL, `Value` for nullable columns, `changes()` via `SELECT changes()`, swallowed
`Statement::finalize` errors, SQLite error text preserved). The community client replaced the
earlier in-repo SQLite 3.55.0 amalgamation, `native.c` and `LICENSE.sqlite`; the old
`SQLITE_DQS=0`/`SQLITE_OMIT_LOAD_EXTENSION` compile flags no longer apply, and the static musl
link (7,454,320 bytes; `not a dynamic executable`) prints
`libffi.a(sqlite3.o): unixDlOpen: Using 'dlopen' in statically linked applications…` from the
extension loader, which the binding's API does not expose, plus the pre-existing MoonBit core
`statx`/`getaddrinfo` warnings (see [limitations](limitations.md) and
[ADR 0032](adr/0032-sqlite-wal-control-plane-store.md)). `console/server` writes no files
directly; its DB writes go through `console/db` for project rows (`/api/projects`) and
tool/build/grant/control-event rows (`/api/tool-proposals`, `/mcp`), while tool artifact files
are written by `console/launcher/tools.mbt` under host-owned `<home>/tools/` (candidates and
the materialized active set; atomic replace; active removed on revoke). `scripts/check-console-security.sh`
allow-lists `console/db` for the `.imported` renames and `console/launcher` for its file-store
writes — there is no vendored SQLite C source to exclude — and `console/core/audit.mbt` no
longer writes a file. The toolhost reads only `<home>/tools/active` and **never reads or writes
`console.db`**; the console remains the single DB writer. The console package count is six (`src`, `server`, `core`, `launcher`, `session`,
`db`) and the tracked interface count is eighteen. `git` is a control-plane dependency of the
console image (`console/launcher/git.mbt`), not a new package, tool or guest import; the
credential boundary is unchanged (the gateway still holds only the model credential, and the
Git token is console-side and never in the gateway, agent or DB).

The DB is host-owned and outside the agent's write reach: locally the agent binds `/state`
read-only and only `sessions/<id>/` + `ephemeral/<id>/` read-write; on K8s the DB is on the
console's own PVC and never mounted into a session Pod. Session records still live in
`sessions/<id>/` and remain model-writable as before; the Freehand "host facts are host-owned"
rule holds because the console's facts are in the DB/snapshots, not in the agent-writable
record.

**Legacy migration.** On first open, one `BEGIN IMMEDIATE` transaction imports
`launches.jsonl`, `console-audit.jsonl` and `files/<session>/{sources,artifacts}.json`, skipping
torn/malformed entries, then best-effort renames each consumed file to `<name>.imported`
(warning only on rename failure); `meta['legacy_imported']='1'` prevents re-import. New
sessions never write those files. A failed import rolls back and leaves the flag unset; rollback
to the old file-based console is manual (restore a pre-migration backup / rename `.imported`
files back with the console stopped). `console.db` backups use SQLite's `.backup`/`VACUUM INTO`,
or stop-and-copy DB + `-wal`/`-shm` together; never copy only the DB while it runs.

**Phase 2/3.** Per-session `session.db` and gateway `usage.db` are Phase 2. Postgres for
multi-node/HA is Phase 3. Phase 1 changes none of the session readers, the usage chain, the MCP
files or the provider-key boundary.

## The control plane: three doors, one data model

The runtime has no interface of its own. `limes` runs one root session and writes it to disk;
everything that *drives* a session reads that directory and adds the one thing a file cannot:
a way to talk back. There are three such doors, and they differ only in what they need to exist.

| door | what it is | needs a service | can start a session |
|---|---|---|---|
| terminal | `limes run` and `watch` / `say` / `stop` | no — the files are enough | yes, `limes run` |
| browser | `ui/`: one static ES module (MoonBit + luna) served by the console, including the operator **Proposals** view over `/api/tool-proposals` | yes: a console process and a token | yes, `POST /api/sessions` |
| API | the console (`limes-console`), JSON over HTTP | yes: a console process and a token | yes, through a `Launcher` |

The browser never touches the disk: it is bytes served from the console plus `fetch` calls to
`/api/*`. The terminal never touches the network: it is the same binary that runs the session.
That asymmetry is deliberate — a browser cannot be given a filesystem, and a machine with no
daemon still needs a way to look at a run. The console is single-operator: one shared bearer
token (`LIMES_CONSOLE_TOKEN`) authenticates every `/api/*` request, the token holder sees
every session under the console's home, and owner fields are attribution for the operator, not
per-user access control.

**One data model, including how the session was approached.** The directory now also answers
which harness ran it and which loop approached each delegated subtask: `meta.json` carries
`harness` plus the component digest, and `log/tasks/index.jsonl` carries the harness of every
delegated task. The API exposes both (`subtasks` on the session detail) and the browser renders
them, so a choice the model made at delegation time is visible without reading the transcript.

**One data model.** A session is still a directory (`$LIMES_HOME/sessions/<id>/`) and one
process owns it at a time (`flock`); the console's own control-plane facts (launches,
idempotency, audit, file-facts metadata) live beside it in `<home>/console.db` (Phase 1 of
ADR 0032), and session records move to a per-session `session.db` only in Phase 2. Two readers
*display* the session directory: Rust `limes-session` serves the
terminal door and `limes watch`; MoonBit `console/session` serves the console API and browser
timeline. Both parse the same small layout, so a change to the displayed format is a change
in two readers plus the host's writer-side parser (`crates/host/src/sessions.rs`), which
takes the lock and writes `meta.json`. They are kept in step by one shared corpus: `tests/fixtures/sessions/` holds one session
directory per semantic case and one golden record per case, and both readers assert they
reproduce every golden (`crates/session/tests/parity.rs`, `console/session/parity_test.mbt`),
so a drift is a test failure in `just check`, not a reviewer's memory. [ADR 0010](adr/0010-moonbit-console.md)
records the split; [ADR 0023](adr/0023-two-readers-one-contract.md) records the decision to
keep two display readers on one contract instead of bridging them. A session the console starts is still that directory
plus a launch record carrying the operator label (`owner`; null for sessions started outside
this console) and, for a P1b project session, an optional `project_id` (omitted otherwise) — the
launcher does not invent a second kind of session. The model's memory is
one level down, in `memory/transcript.json`, so a deployment can mount that directory into
the sandbox
(ADR 0009 §5); a session written before that move is read through the old `transcript.json`
name, which the host turns into a relative symlink at run start (`prepare_transcript` in
`crates/host/src/agent_host.rs`). Both readers prefer the canonical path and fall back to the
old one, so both generations display.

**Who writes what.** Every file has exactly one writer, and the writers fall into two classes:
the people-side (trusted input to the agent) and the agent-side (untrusted content for a
person).

| file | writer | read by | is it evidence? |
|---|---|---|---|
| `memory/transcript.json` (old name `transcript.json`, a symlink) | the model (it reads it back each turn) | the model | no — the model's own memory |
| `human/inbox.jsonl` | a person: the console API or `limes say` | the host, read-only mounted into the agent | yes — the model cannot write it |
| `human/files/<relpath>` (P1a) | a person: the console's human-file attach for a running session | the agent through shell at `/human/files/…` (mount read-only); the console read-only for the list | yes — the model cannot write, overwrite or delete it; attaches send no message; dirs `0755`/files `0644` (agent-readable, not secret) |
| `human/project.md` (P1b) | the operator's Project instructions, written by the console launcher for a project session | the agent through shell at `/human/project.md` (mount read-only; on K8s only when the human claim is shared); the console read-only | operator-authored environment input, not prompt-injected and not policy; the model reads it only if it chooses; dirs `0755`/files `0644` |
| `host.pid` | the host (publishes its pid) | the console and `limes stop`, which check it and send `SIGUSR1` | yes — a signal path, not a writable stop file |
| `meta.json`, `log/` | the host | the console, `limes show` | display only |
| `log/live-command.txt` (only while a single foreground command runs) | the host | `limes watch` | no — best-effort display tail, removed when the command ends |
| `exec.jsonl` | the host, chained | `limes watch`, the console, `limes-audit` | the host's word; the model can rewrite it — see [limitations](limitations.md) |
| `usage.jsonl` | the gateway, chained | `limes-audit`, the console's quotas | yes, outside the sandbox's reach |
| `console.db` → `launches` (with optional `project_id`), `console_audit` (append-only, 11 actions); `file_sessions` (`files`/`empty`/`repo`), `sources` (uploads or one Git row with `url`/`ref`/`commit`), `projects`, `human_files`, `artifacts` (`from` may be `declared`) | `console/db` (called by `console/launcher` and `console/core`); the one-time legacy importer | the console only — `0600`, host-owned, outside the agent-writable `sessions/<id>/`; the agent can read `console.db` read-only locally and cannot see it on the K8s shared claim; never a Git token | yes — what the console started/stopped, the operator label, audit rows (`attach`, `artifact_pin`, `artifact_download`, `human_file`, `git_push`, `project_create`/`update`/`delete`), file facts, Projects and resolved repo commits; never injected into the model's context |
| `files/<session>/artifacts/<id>/…` (snapshot blobs; legacy `*.json.imported` markers) | the console's launcher (`console/launcher/files.mbt`) | the console only — host-owned, outside the agent-writable `sessions/<session>/`; the agent can read `files/` read-only on the local `/state` bind and cannot see it on the K8s shared claim | snapshot bytes of what was kept; never injected into the model's context |
| `launches.jsonl`, `console-audit.jsonl`, `files/<session>/{sources,artifacts}.json` | legacy only — imported once into `console.db` on first open, then renamed `.imported` | the console importer only; never written by new sessions | inert old inputs after import; not the live store |
| `workspaces/<session>/sources/…` | the console's launcher (`console/launcher/files.mbt`), before launch | the console read-only; the agent sees it only through the read-only seed at `/work` | the materialized upload seed bytes — read-only to the agent |
| `workspaces/<session>/` + `.git/` (P1b repo mode) | the console's launcher (`console/launcher/git.mbt`), before launch | the console read-only; the agent sees it only through the read-only seed at `/work`; `.git` is copied to the work copy and excluded from `workspace.diff` | the cloned repository at the resolved commit — read-only to the agent; the remote branch is written only by a person's push |
| `uploads/<upload-id>/…` | the console's launcher (staged by the server's upload stream) | the console only; TTL-swept | staging only — never a source until the session is created |

**One resolution for the human side.** A launched session mounts its human directory read-only
at `/human` (so `inbox.jsonl`, P1a's `files/` and P1b's `project.md` are reachable there; the
console writes `human/files/<relpath>` and `human/project.md` on the same directory); a session
started by hand keeps it under its own directory. The Rust CLI resolves
it through `limes_session::human_inbox_for` and the MoonBit console through the matching rule in
`console/session` (`LIMES_HUMAN_DIR` override, else the launched shape, else the session
default), because the three doors used to disagree about it and a message could land in a file
nobody read. [ADR 0006](adr/0006-console-control-plane.md) has the reasoning; the
launcher backends — `none` (read-only), `socket` on a single host (legacy
`local`/`kiri`/`docker`/`podman` host-CLI profiles remain for compatibility), and `k8s` — are
in the console's own [README](../console/README.md), [local-first](local-first.md) and
[deploying](deploy.md#the-console-optional). The console itself is the MoonBit module
`console/` on MoonBack 0.9.0 ([ADR 0010](adr/0010-moonbit-console.md)): `console/server` is
the only MoonBack contact point, `console/core`, `console/launcher` and `console/session`
stay framework-free and testable without a socket, and the console is the LLM-provider control plane and credential source; the session gateway
holds only a lease's in-memory copy.

### The optional edge

`edge/` is an optional MoonBit ASGI process outside the four boundaries above. It exposes
OpenAI/Anthropic wire endpoints, ACP, A2A and an Agent Skills index, and maps each external
request to one limes session through the console's normal `/api/sessions` path. It holds only
the single-operator console bearer token; it holds no provider key, MCP key or loop policy.
It is not part of the credential gateway's TCB, and it is not deployed by default. See
[edge/README.md](../edge/README.md).

## The contract

`kernel/wit-agent/world.wit` (`package limes:agent@0.3.0`) is the only contract that matters:

```wit
world limes-agent {
    import work;      // execute(shell, timeout-s) -> result<exec-result, string>
                      // execute-until(shell, timeout-s, stop-on: list<string>, hang-s)  stops on
                      //   the first matching pattern, or when no output arrives for hang-s
                      // execute-many(list<command>) -> list<result<exec-result, string>>
                      // execute-stream(shell, timeout-s, hang-s) -> result<stream<exec-event>, string>
                      //   exec-event = chunk(string) | finished(exec-result) | failed(string)
                      // spawn/poll/wait/cancel/all over background work:
                      //   kind=shell  -> a command, output to a log file
                      //   kind=agent  -> another instance, on the harness it names
    import control;   // recv(timeout-s) -> option<string>, the human's channel
    import memory;    // read() -> string / write(transcript) -> result<_, string>
    import llm;       // complete(messages) -> result<string, string>
    import state;     // settings() -> settings-snapshot { max-turns, context-limit,
                      //              max-cost-micros, subagents, harnesses }
                      // usage()    -> usage-snapshot { input, output, cached tokens,
                      //              cost-micros, elapsed }
    export agent;     // run(task), prompt(), version()
}
```

Five imports, not seven: the five are the `0.2.0` regrouping of the former seven by what
they bound. `work` is the model's hand on the machine and on background work (`executor` +
`tasks`); `state` is what the host sets and reports (`config` + `meter`); `control`, `memory`
and `llm` are unchanged from the seven-import world. The regrouping was pure: every
`work`/`memory`/`control`/`llm` method kept its name, and the two state accessors were
renamed (`config.current` -> `state.settings`, `meter.current` -> `state.usage`) with their
records becoming `settings-snapshot` / `usage-snapshot`, because one WIT interface cannot hold
two names; the mapping is in the 2026-12-14 update of [ADR 0002](adr/0002-rust-host.md).

`0.3.0` is the current breaking bump: `execute-until` gained a pattern list and a hang window,
and `work` gained `execute-stream` with `exec-event`; the five imports, the other interfaces
and the shape of `exec-result` are unchanged. A component built for `0.2.0` is refused and must
be rebuilt; so must one built for `0.1.0` (which a `0.2.0` host already refused).
[ADR 0027](adr/0027-streaming-observations-implemented.md) records the streaming change.

Every one of those signatures is a deliberate choice, not a convenience:

- **`work.execute(shell, timeout_s)` — not `(cmd, args)`.** Freehand's primitive is a shell
  line, and *time* is the lever the model must hold: a fixed cutoff turns one long wait into
  hundreds of polls (Freehand measured 334 polling calls at 10× the cost of an agent that
  set its own timeout). Argument-list execution would look safer and would take that lever
  away.
- **`execute-many` exists, and the model asks for it in its reply.** Independent commands
  run concurrently because the model batches them, not because a harness heuristic guessed
  which ones are independent. A reply may carry
  `{"action":"exec","commands":[...]}`; results come back in input order. Measured: two 1 s
  commands in one batch take ~1.15 s.
- **`execute-until` stops on an output pattern, or on silence.** The model names the text it
  is waiting for — `error:`, `tests passed`, a URL — as a string or a list, and the host
  watches the output while the command runs, killing the process group the moment the first
  matching pattern (in list order) appears; a `hang_s` window does the same when the command
  stops producing output altogether. A build that fails in the first two seconds then ends in
  the first two seconds instead of running to its deadline. Measured: a 10 s loop stopped at
  0.6 s. Patterns are literal substrings, at most 16 of them, each at most 256 characters.
- **`execute-stream` lets the guest react mid-command, and nothing more.** The model asks for
  `stream: true`; the host returns `result<stream<exec-event>, string>` whose `chunk` events
  are raw output as it arrives and whose single terminal `finished` / `failed` event carries
  the result. The guest loop reads the chunks and can drop the stream on a pattern it
  matched, which kills the command's process group; the host records the same `exec` row and
  journal facts. What the model sees is unchanged — it still gets the result at the end of the
  turn — so the stream is guest/harness policy, not live model observation
  ([ADR 0027](adr/0027-streaming-observations-implemented.md)). While a single foreground
  command runs (plain `execute` included; batch commands do not share one tail), the host
  also keeps a best-effort `<session>/log/live-command.txt` for `limes watch`.
- **`work.spawn` gives the model a handle, not a scheduler.** Background work is started, polled,
  waited on and cancelled — the model decides when. The host owns the process: `cancel` and a
  task's own deadline kill its whole process group, and a session never ends with a live task
  behind it. A command's output goes to `log/tasks/<id>.out` rather than into the reply, so
  polling does not grow the transcript.
- **One lifecycle, two kinds.** `kind: "shell"` is a command (spends CPU); `kind: "agent"` is
  another instance of this agent with its own context and session directory (spends tokens on
  every turn). They share spawn/poll/wait/cancel/all because the lifecycle is identical —
  keeping two copies of it duplicated every cap, every cleanup path and every bug. `kind`
  is what tells the model which cost it is buying.
- **Agent tasks are opt-in per run (`limes run --allow-subagents`), and off otherwise.** A sub-agent is a second
  model loop; discovering it should be a decision, not a surprise. With the flag off the
  prompt does not mention sub-agents at all (374 words instead of 490), the guest refuses an
  `agent` spawn locally *before* calling the host, and the host refuses it again if anything
  bypasses that — the refusal says only "not available in this session", never the switch's
  name, because the model cannot set it and should not be taught to ask. The old
  `LIMES_SUBAGENTS` environment variable is deliberately **ignored**: an inherited
  environment must not start a second model loop, so enabling it is an argument on the
  command line. `limes doctor` says so when the variable is set. It is the same shape as a background task, over a different object: a sub-agent is
  another instance of the same component with its own context and its own session
  directory; the model gets a handle and decides how much parallelism is worth its cost.
  The harness supplies the mechanism, never the number. Measured: four sub-agents plus the
  parent ran on **10 threads** before M0 (one driver thread for the whole tree); M0 gives
  each agent job its own worker thread, bounded by `LIMES_MAX_SUBAGENTS`.
  `spawn` also takes an optional `workdir`, because sub-agents share the parent's directory by
  default and two agents doing read-modify-write on the same file lose updates silently
  (measured: a 200-increment counter ended at 101, and two `git commit`s collided on
  `.git/index.lock`).
- **`memory.read` / `memory.write` — not `append` / `truncate`.** The whole transcript moves
  as one value, so nothing in the interface suggests when or what to forget. And the model
  reaches the same file directly: every command runs with `LIMES_TRANSCRIPT` pointing at it,
  and the transcript is re-read from disk at the top of every turn, so an edit made with
  `jq`/`sed` is what the model sees next — the harness never overwrites it.
- **`state.usage()` reports numbers, never advice — and the model can read them.** Every observation
  ends with one line: turn, message count, context size against the model's own limit,
  cumulative tokens, cumulative cost, elapsed time. The host never says "you should compact
  now"; it says what was spent.

There is **no threshold compaction**. An earlier version trimmed to the last 12/24 messages
at 75%/90% of the window; that is exactly the preset Freehand's ablation measured as +19%
cost at unchanged accuracy, and it took the decision away from the model. It is gone: the
only automatic trim left is the one-shot fallback when the provider itself answers
"context too long".

### Where the types are, and where a string is

| boundary | state |
|---|---|
| host ↔ component (5 imports, 3 exports) | **fully typed**, generated by wit-bindgen and checked by wasmtime |
| `turn`, `ctx_tokens`, `timeout_s`, budget, usage | **numbers**, not strings |
| the model's reply | a string — it is model output and cannot be typed in advance |
| the compiled action | a real enum inside the guest |
| the model's own `bash -lc` line | **is a shell line, by design** |

Type safety protects the harness boundary: model bytes are never spliced into the host's own
command, and the host never parses model text. It does not — and cannot — make the model's
own commands safe. Containment is the container's job.

### Harnesses: one loop, a policy per component

The loop is one implementation (`kernel/loop/`); a **harness** is a thin entry package that
gives it a policy and a component of its own. Six exist in the tree: `minimal` (no extra
policy, what a run loads unless told otherwise), `plan` (asks for a short numbered plan first
and re-states its position every third turn), and the four profile loops `code`, `verify`,
`research` and `code-moonbit`. The shipped `limes:dev` image carries all six components; a
deployment opts in with `LIMES_HARNESSES`, and the toolchain for `code`/`verify`/
`code-moonbit` remains a deployment concern.

Which harness runs a task or a subtask is the **model's** decision, made when it delegates:

- the operator loads a named set: `LIMES_HARNESSES="plan=build/components/limes-harness-plan.component.wasm"`;
- `work.spawn(kind = agent)` carries `harness` and **must** name one of them — a missing or
  unknown name is a refused turn that lists the set, and a `shell` task may not name one;
- `state.settings().harnesses` gives the model the names and one-line hints, which the shared
  prompt renders as a capability notice;
- the host loads each component with the **same linker**, so a harness has the same five
  imports and no WASI; the tree budget, the credential boundary and the ledger are runtime
  properties that no choice of loop can change;
- `log/tasks/index.jsonl` records which harness ran which subtask, and every `meta.json`
  (the root's and each sub-agent's) carries `harness` plus `component_sha256`: the loop's
  name and the digest of the bytes that ran it. Recorded is not pinned — only
  `LIMES_AGENT_SHA256` pins the run's own component.

The root session's harness is the component the run was started with (`minimal`). Each level
chooses for the next; the rule is recursive and every edge is recorded. [ADR
0008](adr/0008-harness-selection.md) records what this deliberately does not do: no hot swap,
no plugin market, no per-harness digest pin yet, no fuel.

**Whole-task delegation, at the prompt boundary (experimental).** The `minimal` prompt now
extends the same choice to the root task. When sub-agents are on and the operator offered more
than one loop, it tells the model it may spawn an agent task naming another offered loop with
the *entire* task as its spec, wait for it, and return the child's summary. It is a capability
notice like the harness list itself, not a new component, import or host route: the guest
prints it, the model decides, and the host only loads the named set and records what ran. The
run's own loop is listed first, so a one-loop run has nowhere to delegate and prints no notice,
and delegating to the running loop is ruled out as self-recursion. The root stays on its launch
component — its `meta.json` still says `minimal` — while the child's record carries the chosen
harness and digest. Nothing is hot-swapped: delegation starts a fresh instance, it does not move
the delegating session.

The four profile loops are components over the same shared loop and the same five imports
(`work`, `control`, `memory`, `llm`, `state`) with no WASI, so no profile can add a capability:

- `code` (CodeAct): represent actions as code — write a script, run it, inspect the result.
- `verify`: draft, check the draft with real commands and tests, revise, and claim done only
  when the evidence is in the workspace.
- `research`: scope the question, gather evidence, read the sources, outline, synthesise, and
  cite the paths and URLs used.
- `code-moonbit`: CodeAct for this repository's own MoonBit; edit `.mbt`, run `moon check` /
  `moon test` / `moon build`, inspect, iterate. It needs a MoonBit toolchain in the image; the
  `limes:code-moonbit` image is also the **builder image for the tool loop** (`limes-forge` +
  `limes-toolhost` + the MoonBit toolchain, [ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)).

`code` and `verify` need a toolchain-carrying image and a workspace the toolchain can write;
`code-moonbit` checks for `moon` and, if missing, installs the official toolchain into the
session's writable area at runtime, so it also fails cleanly when offline. `limes:dev` ships
the components but not the toolchains. `research` has
no typed embedding or retrieval import: discovery
is ordinary commands and MCP. The selector component that would choose a loop for a model that
declines is still a fallback, not implemented, and consensus is not implemented either. None of
the four profiles has passed the bench gate in [roadmap](roadmap.md); [limitations](limitations.md)
has the gaps.

## How a step flows

```
limes run "task"                      ← one process, one root session, one Store
  ├─ one Store<HostState> + one component instance
  ├─ takes an exclusive lock on the session directory
  ├─ binds the five imports and calls the guest's run(task)
  └─ then does nothing else; the loop is kernel/agent/agent.mbt
        │
        ├─ memory.read() ──→ the guest's own transcript
        ├─ first run: system prompt (owned by the kernel) + the user's task
        └─ loop {
              llm.complete(messages)                      (async: awaits the API)
                 host: ureq/rustls → API; decode content; charge reported usage
              state.usage()
                 over the ceiling? → Err, the run ends
              protocol.step(turn, ctx_tokens, ctx_limit, reply)
                 compile the reply into one canonical action:
                   exec(shell, timeout_s[, stop_on][, hang_s][, stream][, background])
                     | exec(commands[]) | done | retry
                 validate: action whitelist, shell sizes, count ≤ 8, timeouts 1..86400,
                           stop_on (string/list, ≤ 16 patterns ≤ 256 chars),
                           hang_s 1..86400, boolean stream
              exec, one command  → work.execute(shell, timeout_s)            (async)
              exec, a batch      → work.execute-many(commands)               (async)
              exec, stop_on/hang → work.execute-until(shell, timeout, patterns, hang_s)
                                     host watches output; first match or silence kills the group
              exec, stream:true  → work.execute-stream(shell, timeout, hang_s)   (async)
                                     guest loop reads chunks; a match or finish drops the
                                     stream, and the host kills the group
              exec, background   → work.spawn("shell", shell, timeout)       (async)
                                     handle returned; output to log/tasks/<id>.out
              a sub-agent        → work.spawn("agent", task, timeout)        (async)
              task poll/wait/cancel/all → work.*                             (async)
                 host: bash -lc in its own process group and user+PID namespace;
                       the deadline kills the group
                       (SIGTERM, 250 ms grace, SIGKILL), results in input order
              retry → the typed reason goes back as a `[harness]` message
              re-read the transcript from disk   ← the model's own edits win
              append the observation + one status line, e.g.
                [turn 4 | 9 msgs | ctx 18.4k/524.2k | 22.1k in / 640 out | $0.0031 | 4m12s]
              memory.write(transcript)   host: atomic rename
           }
```

The host has no `for turn in …` loop. It calls `run` once; the loop is
`kernel/agent/agent.mbt`.

### Why the ABI is async, and what it costs

The async ABI's headline purchase is that **many component instances can be parked at once on
one bounded thread pool**; the other is the stream in `execute-stream`, which lets the guest
read chunks while a command runs. A synchronous call would otherwise behave the same, because
the guest has nothing else to do while it waits.

The first matters because a model can spawn sub-agents. Each
sub-agent is another instance with its own store; a thread per sub-agent would cap parallelism
at the thread count and cost a stack each. On the async ABI they are fibers — measured in
`crates/host/tests/concurrency.rs`, six sessions parked on a command finish in ~1.4 s with the
thread count unchanged.

What the shipped CLI does *not* do today is use it for concurrent root sessions: `limes run`
is one root session per process by design, because how many independent tasks run at once
belongs to the operator (more containers), not the runtime. The instances that do use it are
sub-agents: before M0 a session tree's children were fibers parked on one driver thread; M0
gives each agent job its own worker thread, so a sub-agent costs a store, a fiber and one
thread (bounded by LIMES_MAX_SUBAGENTS); a streaming command parks a fiber on the read loop.
For a root session that never delegates and never streams, the async ABI is a cost paid ahead
of those capabilities:

| | sync ABI | async ABI (now) |
|---|---|---|
| threads for one session | 1 | 9 measured (main + tokio workers = cores) |
| component | 96 KB | 184 KB (+41.5 KB was the async runtime alone) |
| static host | 11.2 MB | 12.7 MB |
| wasmtime feature | `component-model` | `component-model-async` — Tier 1 on wasmtime 51 (fuzzed; a default cargo feature since 48; it was labelled *"very incomplete"* before 50, and that caveat now covers only off-by-default extensions) |

That trade is deliberate and recorded in [ADR 0002](adr/0002-rust-host.md): keep the
substrate for model-spawned sub-agents, and keep a test that fails if the pooling property
ever regresses.

## MCP tool capability after the proxy

The MCP integration is the CLI path (`limes-mcp` through the per-session gateway), documented
in [ADR 0013](adr/0013-mcp-gateway.md). **The five imports stay final and there is no typed
`tools` import:** [ADR 0014](adr/0014-tools-capability.md)'s typed capability was rejected as
not a clean design when the tool loop closed ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)).
The constrained `limes-mcp` bridge is the chosen call path: with `shell: false` the host permits
only a `limes-mcp` invocation and rejects metacharacters, arbitrary binaries and background
work, so the model reaches tools without a general shell and without a sixth capability. The
costs are accepted and stated: each call is one shell + CLI round trip, and it needs the gateway
reachable from where the command runs.

Tool artifacts, the builder (`limes-forge`), the minimal runner (`limes-toolhost`) and the
default tool-first capability profile are recorded in
[ADR 0017](adr/0017-tool-artifacts-and-toolhost.md); the closed loop — builder in
`limes:code-moonbit`, the `limes-toolhost` service image, the `register` helper, console registry
hot reload, local MCP env wiring (now containerized) and the E2E session test — in
[ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md). The console records
the optional artifact metadata on each MCP server entry and serves it read-only, secret-free,
at `GET /api/tools`; it validates and hot-reloads the registry, writes the catalog, and never
executes a tool or spawns a toolhost ([docs/mcp.md](mcp.md)). The builder image and the
toolhost service image are separate (`limes:code-moonbit` vs `limes-toolhost:dev`), and the
toolhost runs under the operator's control with no compiler and no key ([deploying](deploy.md#tools-and-the-toolhost-image)).

**Model-proposed tool sedimentation (Phase 1, ADR 0033).** The model-facing primitive is an
MCP tool on the console, not a typed import: `limes_control` (synthesized when proposals are on
and the console knows its own URL) exposes `tool.propose`; the gateway routes it through the
normal `limes-mcp → gateway → console` path and adds `x-limes-session-id` only for that lease
(`session_header: true`), never for external/operator/DB-toolhost servers. The console
validates the manifest/Wasm from the session work copy and writes candidate artifacts under
`<home>/tools/candidates/`; `console.db` schema v4 records tools, builds, capability grants
and the append-only control-event log. Empty-permission pure-compute tools auto-activate
(session scope by default; operator policy `LIMES_TOOL_AUTO_GLOBAL=1` allows shared); tools
requesting `fs`/`net`/`env`/`process` stay pending until the operator grants the requested
capabilities via the console's **Proposals** view or `/api/tool-proposals`
(grant/reject/revoke; the view shows facts and offers only those three actions). The operator pre-provisions the
toolhost once with `serve --tools-dir <home>/tools/active`; the console materializes/removes
active directories and rewrites catalogs, and the toolhost serves `/mcp/<name>` and hot-reloads
without reading the DB. `LIMES_TOOLHOST_URL` turns active DB tools into catalog servers
`limes_tool_<name>`; unset leaves them `served:false`. Per-session catalogs are
`<home>/mcp/catalogs/<session>.json`; `limes_control`/`limes_tool_*` are reserved in the
operator registry. This does not change the credential boundary, the five imports, the
builder image or the operator-managed, DB-free toolhost.

**Freehand check (ADR 0033).** The model decides whether an implementation is worth keeping,
what to propose, which tools to call, whether to retry after a rejection and whether to use the
tool plane at all. The environment supplies facts and bounds — validation results, quota and
capability denials, pending/granted/`served` states — not hidden prompt policy. The operator
holds capability authority (grant/deny/revoke, auto-global policy); the operator's action is
never a judgment that the abstraction is good. No automatic capture of successful commands, no
capability-gap counter, no `reusable` flag on ordinary calls, no host-side auto-proposal, no
per-command/per-file approval, and no host rewriting of the model's source or artifact. Host
records are host-owned; the model sees its per-session catalog and tool results. Phase 1
explicitly excludes auto-deopt, shell fallback/executor routing, workspace tools, partial
capability narrowing/effective manifests, `value_ref`/secret broker, multi-node, OCI
signing/marketplace, automatic tool use/recommendation/prompt injection and usage claims. See
[mcp.md](mcp.md#model-proposed-tools-adr-0033-phase-1) and
[ADR 0033](adr/0033-model-proposed-tool-sedimentation.md#freehand-check).

## What the toolchain actually allows

Each of these was measured, not assumed (wasmtime 48.0.11, MoonBit 0.1.20261126,
wit-bindgen 0.64.0, wasm-tools 1.264.0); the answers were re-checked on wasmtime 51.0.2
(2026-12-20) with no WIT or guest-ABI change (see [ADR 0009](adr/0009-execution-sandbox-split.md)).
Current pins: wasmtime 51.0.2, wit-bindgen 0.64.1, wasm-tools 1.264.0.
Full reasoning in [ADR 0001](adr/0001-kernel-boundary.md) and
[ADR 0002](adr/0002-rust-host.md).

| Question | Answer |
|---|---|
| Can MoonBit emit a component? | **Yes**: `wit-bindgen moonbit` + `wasm-tools component embed/new`. `wasmtime run --invoke 'add(10,20)'` → `30`. |
| Can stock `wasmtime` serve custom imports? | No. Only WASI; a custom import needs an embedded host — which is why `limes` exists. |
| Can the guest spawn a process or open a socket? | No. WASI has no `spawn`; preview1 under wasmtime has no usable `sock_open`. |
| `wasi:http` from the guest? | Reachable from a component in principle, but the outgoing handler is an `async` WIT function. |
| `async func` from MoonBit? | **Yes, and it is what this runtime uses.** All twelve imported/exported functions that can wait are `async func`: the nine `work` methods (`execute`, `execute-until`, `execute-stream`, `execute-many`, `spawn`, `poll`, `wait`, `cancel`, `all`), `control.recv`, `llm.complete` and the `run` export (`prompt` and `version` are declared async too but return immediately). The host serves them with concurrent host functions. Since wasmtime 48 `component-model-async` is a **default cargo feature** (this host enables it on the engine: `Config::wasm_component_model_async(true)`), and wasmtime 51.0.2 lists the async proposal as **Tier 1** (fuzzed). The *"very incomplete"* caveat now covers only off-by-default extensions (`error-context`, more async options, async-stackful, threading, memory64, fixed-length lists). See [async-architecture.md](async-architecture.md#abi-notes-measured). |
| `stream` / `future` from MoonBit? | **Yes, and Limes uses streams now.** wit-bindgen 0.64.x generates `@async-core.Stream[T]` / `Future[T]`; wasmtime 51.0.2 has `StreamReader`/`StreamProducer` with backpressure and cancellation. WIT 0.3.0's `execute-stream` returns `result<stream<exec-event>, string>`; the host feeds it from a `StreamProducer<HostState>` and the guest loop reads chunks and drops the stream to stop the command ([ADR 0027](adr/0027-streaming-observations-implemented.md)). `error-context` remains the exception: wasmtime leaves it off by default and the MoonBit generator panics on it; streams cannot combine with fixed-length lists, the host producer/consumer traits have no `close()` hook, and the per-store default fiber cap (`max_fibers`, 64) bounds concurrent streams. `future<T>` is still unused. |

So `llm`, `work`, `control`'s parked `recv` and the exports are **async**, and `memory` and
`state` stay synchronous because they never wait. Measured: two sessions that each sleep
1.5 s finish in 1.66 s together when driven by one process, and two 1 s commands issued in
one turn take 1.01 s instead of 2.02 s.

