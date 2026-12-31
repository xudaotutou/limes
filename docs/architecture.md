# Architecture and contract

**On this page:** [Architecture](#architecture) · [Sandbox boundary](#the-sandbox-boundary-adr-0009-provider-based-phase-a) · [Meter](#the-meter) · [Model layer](#the-model-layer) · [Where things run](#where-things-run-the-console-container-and-the-launcher-seam) · [Soft stop](#soft-stop-by-launcher) · [Session files](#session-files-sources-workspace-artifacts) · [Storage](#storage-and-trust-domains-sqlite-wal-plus-files) · [Storage layers](#storage-layers-durable-facts-and-the-sqlite-control-plane) · [Control plane](#the-control-plane-three-doors-one-data-model) · [Edge](#the-optional-edge) · [Contract](#the-contract) · [Harnesses](#harnesses-one-loop-a-policy-per-component) · [Step flow](#how-a-step-flows) · [Async ABI](#why-the-abi-is-async-and-what-it-costs) · [MCP capability](#mcp-tool-capability-after-the-proxy) · [Toolchain](#what-the-toolchain-actually-allows)
## Architecture

```
[ host machine ]
  └── Podman rootless, hardened (uid 1000, no daemon, cap-drop ALL)  ← boundary 1: OS
        │   namespaces / cgroups / read-only rootfs / filesystem / network
        │
        ├── agent container ────────────────────────────────────────────────────────
        │     │   image: limes:dev (shipped) or limes:toolbox (jj, ADR 0007)
        │     ├── limes (Rust, static musl, ~13 MB)           ← boundary 2: system host
        │     │     embeds wasmtime 51; supplies capabilities, makes no decisions
        │     │     one root session per process; a session tree lives in it
        │     │     several tasks are several deployments (agent + optional sandbox)
        │     │     holds: processes, disk, sockets, budget — and no credential
        │     │     each `bash -lc` runs in its own user+PID namespace (ADR 0004)
        │     │
        │     ├── limes-agent.component.wasm (MoonBit, ~250 KB) ← boundary 3: logic host
        │     │     the `minimal` harness: one warm instance per session, the agent brain
        │     ├── limes-harness-plan.component.wasm (MoonBit, ~250 KB)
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
              limes-llm-gateway (MoonBit, native; dynamic musl in the image, ~2.6 MB,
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

Everything a component cannot do is a typed import; everything the model should decide is inside the component. The guest cannot open sockets, spawn processes or read the key (WIT boundary); each command runs in its own user+PID namespace, unable to see or signal `limes` (ADR 0004, v0.15). Filesystem and network stay shared with the command — the container-level question ADR 0004 leaves open, answered by [ADR 0009](adr/0009-execution-sandbox-split.md) (provider-based since 2026-12-13) by moving the executor to a sandbox container/Pod or a provider's sandbox.

### Command isolation

A command is an ordinary process: the WIT boundary says nothing about it; `bash -lc` does what the container permits but can no longer see or signal the runtime. Each command is wrapped in its own user+PID namespace with the image's busybox applet (`busybox unshare -U -p -f --mount-proc`):

| property | result |
|---|---|
| visibility | `ps` shows only the command; `kill -0 <limes pid>` → `No such process` |
| cost | +1.38 ms per command (300 × `bash -lc "echo hi"`: 6.85 → 8.23 ms) |
| ownership | files still land as uid 1000; inside the namespace `id` reports `nobody` (unmapped) |
| deadline | unchanged: the wrapper is the group leader, so the group kill reaches everything, and the namespace's init dies with the command |
| fallback | a host that forbids nested namespaces degrades to the shared namespace; `limes doctor` prints `commands: own PID namespace` or `shared PID namespace`, and `LIMES_ISOLATE_COMMANDS=0` forces the old behaviour |

The subreaper sweep stays for the fallback path (a `setsid` escapee is reclaimed there); its tests force isolation off so both stay covered. What this deliberately does **not** separate: the filesystem (same uid, same session directory) and the network — still the container-level question in ADR 0004.

### Local sandbox mode (bubblewrap)

The optional local sandbox narrows those two without a container, a daemon or a second image role. `LIMES_LOCAL_SANDBOX` selects it per run:

| value | behaviour |
|---|---|
| `none` (default) | the wrapper above and nothing more |
| `bwrap` | each command runs under `bwrap` with a minimal read-only root (the toolchain, `/etc`), the workdir and `<session>/memory` writable, and the session root not mounted at all; a nested CLI `LIMES_HOME` inside the workdir is hidden with a fresh tmpfs, and when `LIMES_HOME` *is* the workdir the private home trees are hidden with tmpfs and host home files replaced with `/dev/null` (the model's own files stay); task workdirs are constrained inside the session workdir so they cannot bind the session root or another host directory |
| `auto` (recommended) | `bwrap` when the probes pass, `none` otherwise; `limes doctor` says which and why |

The session root stays out of view: `meta.json`, `exec.jsonl` and the human directory are unbound; `<session>/memory` is bound, so `$LIMES_TRANSCRIPT` keeps its absolute path and commands can still edit the transcript with `jq`/`sed`. A nested CLI `LIMES_HOME=$work/.limes` is hidden with a fresh tmpfs right after the workdir bind, then `memory/`, `log/tasks/`, `skills/` and catalogs are bound back inside; when `LIMES_HOME` *is* the workdir, the workdir itself cannot be hidden and only the `sessions/` root is hidden (other home content is workdir content). Task workdirs are constrained inside the session workdir (bwrap also refuses a workdir inside/equal to the session or symlinked). Network is separate: `LIMES_LOCAL_SANDBOX_NET=share` (default) keeps the host namespace (egress + loopback gateway); `isolate` gives loopback only, cutting egress *and* gateway — no mode keeps one without an egress proxy, and none ships. `LIMES_BWRAP` names the binary (Alpine `bubblewrap`, ~72 KB); `nsjail` is not implemented.

Blast radius, not trust boundary: still a host-kernel process, no cgroups, no syscall filter; nested user/PID-namespace limits apply inside containers (probed, omitted if unavailable, reported). Production isolation stays a remote provider or the sandbox boundary below; OpenSandbox is mock-tested only with real integration deferred (2026-12-20), so active execution-sandbox work is local bwrap and active Wasm work is the tool plane. In-house Wasm workloads are deferred ([ADR 0028](adr/0028-wasm-workloads-deferred-adopt-oss.md), [wasm-provider.md](wasm-provider.md)); [limitations](limitations.md) lists the exact gaps.

### The sandbox boundary (ADR 0009: provider-based, Phase A)

The diagram above is today's default (Tier 0), and its container *is* the execution boundary: commands share the agent's filesystem, network namespace and uid — hence the loopback gateway, sibling sessions, writable `exec.jsonl` and `stop`. [ADR 0009](adr/0009-execution-sandbox-split.md) moves the executor one boundary out; its 2026-12-13 revision made the remote half a **provider**, not an in-repo daemon:

| Tier | shape | sandbox | kernel boundary |
|---|---|---|---|
| 0 | one container (default today) | same container as `limes` | shared |
| 1 | podman / Docker Compose / Kiri, single host | provider sandbox container on its own network (OpenSandbox Docker runtime + `execd`) | shared (optional host `runsc`, not promised) |
| 2 | K3s, no RuntimeClass | provider sandbox Pod (OpenSandbox Kubernetes runtime, agent-sandbox workload provider) reached over the Pod network | shared |
| 3 | K3s + `RuntimeClass: gvisor` or `kata` | provider sandbox Pod with its own syscall/kernel boundary | **separate** |

**The provider boundary.** The host implements no remote isolation, lifecycle or supervision; it talks to a **`SandboxProvider`/`SandboxSession` SPI** in `crates/host/src/sandbox.rs` (capability declarations + mock conformance backends), one `Arc<dyn Sandbox>` per session in `HostState` — no host/WIT change per backend. First provider `crates/host/src/sandbox_opensandbox.rs`: OpenSandbox lifecycle (`POST /v1/sandboxes`, poll until `Running`, `DELETE`) and injected `execd` data plane (foreground SSE, background commands, log cursor, `interrupt`), configured from `OPENSANDBOX_*`, selected by `LIMES_SANDBOX=opensandbox` or `auto` (only with `OPENSANDBOX_ENDPOINT`); unreachable configured provider fails the run — never a silent downgrade to `local`.

**Priority (2026-12-20).** Real OpenSandbox integration is deferred: SPI, client and mock tests remain; active execution-sandbox work is local sandbox, active Wasm work the tool-plane closed loop (ADR 0028). **G1** single-host PoC (create/exec/volumes/network), **G2** target-machine bwrap probes, **G3** K3s + gVisor/Kata + PVC. PVC/named-volume mode is implemented and wired into `deploy/opensandbox/` (host mode stays default); the **task-log contract** (`Task.at` is an `execd` URL, not a readable path) is open; K8s transcript-sharing still needs a real-cluster PoC. `sandboxd`/UDS was **removed**; `LIMES_SANDBOX` accepts only `local|auto|opensandbox` (`uds`/`tcp` are startup errors). Profiles: [deploying](deploy.md#opensandbox-experimental-provider-profile-real-integration-deferred).

The provider executes **OCI images and commands**. Wasm workloads are **deferred** (ADR 0028): a concrete need adopts a mature open-source runtime behind the same boundaries (`work`/`SandboxProvider` and/or its own container), per [Wasm workloads](wasm-provider.md); never the host's five-import linker. `wasmtime` is embedded for the loop and a **separate** runtime serves tools (later Wasm workloads); consumer path: Kiri/Docker (no K3s) + `bwrap` in the agent container + that runtime in its own container (own network namespace; standalone host process only as no-container fallback).

The loop and WIT contract keep their shape: the host still serves `work`, implementation behind the `Sandbox` trait (`LocalSandbox` stays the Tier 0 fallback). The sandbox side has the provider container/Pod, toolchain and workspace, with **no `limes`, key, session metadata, human directory or `stop` file**. One small `memory/` directory is shared so commands can still edit `transcript.json` with `sed`/`jq` (by decision). Since the transcript is `<session>/memory/transcript.json` (pre-M2 `<session>/transcript.json` remains a symlink), deployments mount **that directory** — `session_memory:/state/sessions/<id>/memory` in Compose, a `memory` volume on both Pods on K3s — never the file (`memory.write` is tmp+rename). Egress stays open; the gain is structural unreachability, not a closed network.

`limes doctor` prints the backend reached — `sandbox: <backend> (reachable: …)` plus a `local-sandbox:` line naming bwrap probes. The decision's target readout (`runtimeclass`, `memory_volume`, `tier=0|1|2|3`) is unimplemented: a Tier 3 claim needs target-node evidence. Defaults: `LIMES_SANDBOX=local`, `LIMES_LOCAL_SANDBOX=none`; [limitations](limitations.md) carries every gap.

### The meter

`state.usage()` reports real spend — input/output/cached tokens, micro-dollars — as reported. When a provider omits `usage`, the host estimates at 4 bytes/token; an estimate with no `LIMES_PRICE_*` set is priced at 0, so set the price knobs if a ceiling must bind a provider that omits usage (reported tokens with no reported cost use 0.15/0.60 by default). The guest reads the numbers; the host sets only a ceiling (`state.settings().max-cost-micros`, from `LIMES_MAX_COST` in USD) and refuses another call once reached. `LIMES_PRICE_IN`/`LIMES_PRICE_OUT`/`LIMES_PRICE_CACHED` (USD per 1M tokens) make micro-dollars exactly `tokens × price`.

```bash
# a run that stops itself at half a millidollar of real, reported usage
LIMES_PRICE_IN=0.15 LIMES_PRICE_OUT=0.60 LIMES_MAX_COST=0.0005 \
  limes run "inspect this repository"
```

### The model layer

One WIT call (`llm.complete(messages) -> string`) hides provider differences. Two request shapes — OpenAI Chat Completions and Anthropic Messages — are chosen by `LIMES_API_STYLE=auto|openai|anthropic` (auto: `anthropic` in the base URL means Messages). The rest is normalisation:

| what the provider varies | what the host does |
|---|---|
| `content` is a string, a block array, or `null` with `reasoning_content` | extracts the text from any of them |
| `finish_reason: length` / `stop_reason: max_tokens` | reports a **truncated** reply, and the guest tells the model to answer shorter instead of failing the run |
| `tool_calls` / `tool_use` | reports **tool-call**, and the guest tells the model this runtime takes one JSON object |
| `content_filter` / `refusal` | reports the refusal with the provider's reason |
| usage named `prompt/completion` or `input/output`, cache fields, a gateway-reported `cost` | one usage record; a reported cost is trusted over the price table |
| `system` inside `messages` vs. a top-level field | moved to the top level for Anthropic, where `max_tokens` is also required |
| HTTP 429/5xx/connect errors | retried with exponential backoff, honouring `Retry-After` (`LIMES_LLM_RETRIES`, default 3) |
| HTTP 400 saying the context is too long | a typed `context-overflow`: the guest retries once with a bounded request view (system + recent messages); the transcript is unchanged; if that view overflows too, the run fails with the typed error |

Errors reach the guest with a stable prefix — `rate-limit`, `auth`, `model-not-found`, `context-overflow`, `bad-request`, `upstream`, `network`, `protocol` — so it reacts instead of guessing from status codes. The context window comes from the endpoint, not a compiled table: `limes models` lists what the endpoint offers (id, context, price per 1M), and the budget uses the configured model's `context_length`. A gateway-reported cost beats `LIMES_PRICE_*`.

**LLM provider management is a console responsibility.** The console owns the `providers`/`provider_sessions` rows in `console.db` (schema v7 since wave 4; v6 audit detail ADR 0036; v5 registries since ADR 0035), the provider credentials in its secret store (`LIMES_CONSOLE_SECRETS_DIR`; DB rows hold only `credential_ref` ids) and per-session choice. A lease-mode gateway carries no provider key: it asks the console-internal `/internal/provider/lease` with its session id, gets one provider's base URL, wire style and credential, injects it upstream and keeps it in memory. Missing console or empty/refused lease is a 503, never a fallback to a gateway env key. The legacy `LIMES_API_KEY`/`LIMES_GATEWAY_KEY_FILE` path remains only for console-less Compose/manual gateway deployments. `serve` starts without a provider; lease requests fail clearly until the person configures one in the console's **Providers** view or `/api/providers`. The per-session override is read and set/cleared with `GET,PUT /api/sessions/{id}/provider`.

### One runtime, and why

There used to be a second driver: a POSIX `sh` script over a pure kernel component with stock `wasmtime`. It was removed:
- **Two runtimes meant two semantics** — budget, resume and error handling kept in step by hand, with a `mkdir` lock that could go stale.
- **Its commands were a scheduler in disguise** — `fleet --tasks --parallel` decided session count; that belongs to the person or the model, not a CLI flag.
- **The kernel logic was already in the agent component** — both build from `kernel/src/protocol.mbt`.

The pure kernel component remains as a **test fixture** (`build/fixtures/limes-kernel.component.wasm`) — the working example of "MoonBit produces a component with zero imports that stock wasmtime can run", the measurement ADR 0001 rests on; it is not in the image.

## Where things run: the console container and the launcher seam

The diagram above is the runtime boundary; the **control plane** is a separate container in every deployment shape ([ADR 0030](adr/0030-containerized-console-and-socket-launcher.md)). No host-native console server exists: the host supplies runtime/cluster, volumes, launcher API and MCP/toolhost network; `limes-console serve` lives in `limes-console:dev`.

### Local-first topology (containerized console)

On a single machine the console is **always a container**. The host runs only the short-lived **host entry** (create/remove the console container and start/stop the P2 bridge), the **container runtime daemon**, the host-side state/config directories, and the browser. The browser talks to the console container for UI/API and **directly** to the loopback host bridge for folder grants; session containers are created by the console through the Engine API on the mounted runtime socket.

```mermaid
flowchart TB
  subgraph HOST["Host machine — Linux/Kiri · Windows+WSL/Kiri · macOS Docker Desktop/OrbStack/Colima"]
    direction LR
    BROWSER["Browser<br/>http://127.0.0.1:18991<br/>+ bridge loopback URL"]
    ENTRY["Host entry (not the console)<br/>Linux: limes-console setup/start/down<br/>Windows/macOS: tools/limes-launcher up/down/status"]
    BRIDGE["P2 host bridge (host process)<br/>127.0.0.1:&lt;ephemeral&gt;<br/>host-bridge.json · no console.db/token"]
    DAEMON["Container runtime daemon<br/>Kiri · Docker · Podman"]
    HOSTFS["Host directories<br/>state: /home/you/.limes (WSL ext4) · macOS volume<br/>config: config.json + secrets/ + git.token"]
    ENTRY -->|"create network + console container; spawn bridge; wait health"| DAEMON
    ENTRY -->|"spawn / stop; 0600 state file"| BRIDGE
    HOSTFS -->|"/state rw · /config ro · /config/secrets rw"| CONSOLE
  end

  subgraph NET["limes-console-net (bridge network)"]
    CONSOLE["limes-console:dev container<br/>limes-console serve + static UI<br/>socket launcher · console.db · registries<br/>secret store · lease endpoints"]
    AGENT["agent container (limes:dev)<br/>limes + wasm components<br/>no provider key · no /config"]
    GW["gateway container<br/>NetworkMode=container:&lt;agent&gt;<br/>leases provider from console<br/>writes /audit/usage.jsonl only"]
    TOOLHOST["limes-toolhost container<br/>serve --tools-dir /tools<br/>reads active tools · writes idempotency state"]
    CONSOLE -->|"Engine API over mounted socket<br/>create/start/stop/inspect agent+gateway"| DAEMON
    CONSOLE -->|"internal lease<br/>http://limes-console:18991/internal/provider/lease"| GW
    CONSOLE -->|"tools/active:ro · tools/state:rw"| TOOLHOST
    AGENT -->|"127.0.0.1:18990 via shared network namespace"| GW
    AGENT -->|"MCP http://limes-toolhost:19876/mcp"| TOOLHOST
  end

  BROWSER <-->|"UI + /api/* · Bearer console token"| CONSOLE
  BROWSER <-->|"folder grants · Bearer bridge token"| BRIDGE
  CONSOLE -.->|"GET /api/host only advertises URL+token<br/>never calls bridge or learns a path"| BRIDGE
  GW -->|"HTTPS with leased key"| PROVIDER["Provider / local mock"]
```

**Boundaries the diagram keeps straight:**

- **The host entry is not the console.** `limes-console` (Linux) or `tools/limes-launcher` (Windows/Kiri, macOS) only creates the network and console container, starts/stops the P2 bridge, waits for `/api/health` and prints the one-time token. On Linux `start` then blocks (or `--detach`); on Windows/macOS `up` returns because the bridge child outlives it. Nothing serves `/api/*` on the host.
- **The console container is the control plane.** It runs `serve` + UI, owns `/state/console.db`, the registries, file store, secret store and lease endpoints, and creates session containers through the mounted runtime socket. It never mounts a host folder and never learns a bridge picker path.
- **Session agent containers get no `/config` and no credential.** They receive the read-only state binds they need (`/state`, `/work`, `/skills`, `/human`), run `limes` + the wasm component and call the gateway at `127.0.0.1:18990` in a shared network namespace. The gateway is the only session container with the leased provider/MCP credential and the only writer of `/audit/usage.jsonl`.
- **The P2 bridge is the one other host process.** It is loopback-only, holds in-memory grants and `<state>/host-bridge.json` (`0600`, no token); the browser calls it directly. The console only advertises `host_bridge: {url, token}` through authenticated `GET /api/host`.
- **Kubernetes is a different launcher, not this host topology** (`LIMES_LAUNCHER=k8s`; no host bridge; Pods instead of containers; parked this iteration).

**Host encodings — same container, different entry and bindings:**

| | Linux Docker/Podman/Kiri | Windows + Kiri/WSL | macOS Docker Desktop/OrbStack/Colima |
|---|---|---|---|
| host entry | native `limes-console setup`/`start`/`down` | Node `tools/limes-launcher up`/`down`/`status` | same Node launcher |
| runtime socket | Docker/Podman default, or `--socket`; **Kiri: `/run/kiri/docker.sock`** (mounted at `/run/runtime.sock`) | Kiri socket in WSL, mounted at `/var/run/docker.sock` | host forwarder socket for Node; VM-side `--daemon-socket` (`/var/run/docker.sock`) mounted for the console |
| console `/state` | host dir `$LIMES_HOME` (local FS; root bootstrap owns it) | default `<WSL home>/.limes` on WSL ext4 (DrvFs refused) | named Docker volume `limes-console-state` |
| config + secrets | `~/.config/limes` + `secrets/` | `%APPDATA%\limes` + `secrets/` | `~/.config/limes` + `secrets/` |
| console user | root bootstrap `0:0`; non-root `uid:gid` + socket group (+ group `0` for Kiri) | `0:0` + group `0` (root console handles DrvFs config/secrets; sessions stay `LIMES_LAUNCHER_USER`, default `1000:1000`) | `0:0` |
| P2 picker | zenity/kdialog or `LIMES_HOST_BRIDGE_PICKER` | PowerShell `FolderBrowserDialog` | `osascript` |

**Live Kiri example (Alma9, verified 2026-12-26).** Kiri 0.3.3 runs as a Linux daemon on the Alma9 host with `/run/kiri/docker.sock`; the console was started as root with `limes-console setup --runtime kiri --socket /run/kiri/docker.sock --image limes:dev --console-image limes-console:dev` and `limes-console start --detach --no-open`. The console container mounted `/root/limes-live/state:/state`, `/root/limes-live/config:/config:ro`, `/root/limes-live/config/secrets:/config/secrets`, and `/run/kiri/docker.sock:/run/runtime.sock:ro`, ran as `0:0` on `limes-console-net` (label `limes/console-network=limes-launcher`), published `127.0.0.1:18991`, and `GET /api/health` returned `{"ok":true}`. The P2 bridge ran as a host process and `GET /api/host` returned its loopback URL/token; the host `host-bridge.json` lived in the state directory.

A session created through `POST /api/sessions` then produced `limes-kiri-live-3` (agent, user `1000:1000`, on `limes-console-net`, seed `/work` read-only, `/state` read-only plus writable session/ephemeral dirs, `/human` and `/skills` read-only) and `limes-kiri-live-3-gateway` (`NetworkMode=container:<agent>`, only `/audit` mounted, `LIMES_PROVIDER_LEASE=1`, `LIMES_CONSOLE_INTERNAL_URL=http://limes-console:18991`). The gateway leased the console-seeded provider, called a host mock at `172.18.0.1:18080` (the `limes-console-net` gateway), and wrote `/state/audit/usage.jsonl`; the session finished `done` with `turns=1`, `in_tokens=120`, `out_tokens=30` and `summary="hello from Kiri live smoke"`. `limes-console down` stopped the host bridge (`host-bridge.json` removed) and removed the console container, leaving session containers and state untouched as documented. The console image and the fresh `limes:dev` runtime image were built locally from this tree with `kiri build`; Kiri's old Dec-16 `limes:dev` image predated provider leasing and failed the same session with `no credential`, which is the expected version mismatch rather than a console bug.

| where | what runs / lives | does not |
|---|---|---|
| host machine | container runtime daemon (Docker/Podman/Kiri); host entry (`limes-console setup`/`start`/`down`/`bridge` Linux, `tools/limes-launcher up`/`down`/`status`/`bridge` Windows/Kiri); local-only **host bridge** (P2) + `host-bridge.json`; state home (`$LIMES_HOME`); config dir (`config.json`, console-owned `secrets/`, optional `git.token`); runtime socket | run console server, agent or gateway (`start` bootstraps); bridge runs host-side, reaches only the picked folder, never reads `console.db` or holds console/provider token |
| console container | `limes-console serve` + static UI on `limes-console-net` as `limes-console`; `/state` rw, `/config` ro, `/config/secrets` rw, `/run/runtime.sock` ro; owns `console.db` (SQLite WAL, schema v7 incl. the outbox) via `console/db` + `console/repo`, the remaining main file store under `/state` via `console/launcher`, the console secret store and tool artifact store via `console/durable` (`secrets.mbt`, `tools.mbt`), imported skill bytes, and MCP catalogs (`mcp/catalog.json`, per-session `mcp/catalogs/<session>.json`, written by `console/durable` behind core's port at explicit boundaries and by the person-triggered reconciler); reads host journal/checkpoint facts read-only via `console/durable` (`GET /api/sessions/{id}/journal`) and runs the retention sweep from `console/durable`; serves `GET,HEAD /api/outbox` and `POST /api/outbox/reconcile` (person token; no outbox UI panel); manages the local `limes-toolhost` container | run commands, treat transcript as model memory, expose a provider key to a session's agent, **call the host bridge, spawn a process, mount a host folder or learn a host path** (P2: browser talks to the bridge; console only advertises URL/token via `GET /api/host`); holds providers/MCP/skills/secrets/toolhost state, leases one provider or MCP credential to a gateway, and probes a saved MCP server's `tools/list` only on a person request |
| session agent container/Pod | `limes` + agent component + model commands; no provider key; local/socket sessions get `<home>/skills` read-only at `/skills` | read console `/config`, the secret store, the gateway lease or usage ledger |
| session gateway container (same network namespace as agent) | `limes-llm-gateway`; leases provider/MCP credential from the console (`http://limes-console:18991` on socket path); writes only its usage ledger (`/audit`) | run commands or read transcript/workspace |
| local toolhost (console-managed) | `limes-toolhost` container from `limes-toolhost:dev` / `ghcr.io/xudaotutou/limes-toolhost` on `limes-console-net`; the console starts/stops/restarts it and reports status; directory mode (`serve --tools-dir /tools`) serves the console-materialized set at `/mcp/<name>`, hot reload; manual mode (`serve <manifest...>`) serves at `/mcp`; an external `LIMES_TOOLHOST_URL` overrides and sets mode `external`; reads the active directory and its own `<home>/tools/state/idempotency.json`, and writes only that state | hold a key, compiler or DB; read/write `console.db`; be published publicly |
| Kubernetes | `limes-console:dev` Deployment (`LIMES_LAUNCHER=k8s`), one Pod per session (agent + gateway), toolhost as separate Service/Pod (`deploy/toolhost-k8s.example.yaml` optional; mounts console state PVC read-only for `--tools-dir`; **K8s toolhost lifecycle and skill delivery out of scope**, ADR 0035), console Service as internal lease URL; with `LIMES_LAUNCHER_STATE_PVC` claim shared (`/state/workspaces` + `/state/ephemeral`; Pod `/work` from `subPath: workspaces/<session>`); `console.db` (schema v7; registry rows + outbox included), snapshots, `tools/`, `skills/`, catalogs on the console's `limes-console-state` PVC; secret values on the `limes-console-secrets` PVC at `/config/secrets` (init container owns/chmods it for uid 1000) | run the console on a host process; without the claim file sources are off; DB/secret/toolhost RWO mounts single-node/single-replica in Phase 1; **no host bridge** (`host_bridge: null`) or local folder picker; K8s toolhost lifecycle and skills ConfigMap stay out of scope; provider lease works with or without a key Secret (lease-only accepted; configured key ignored with a warning) |
| legacy host-CLI launcher (archived docs) | `serve` with `LIMES_LAUNCHER=local\|kiri\|docker\|podman`: console launches containers via runtime CLI on the host | not a deployment shape; kept for compatibility/tests — [archive/legacy-host-cli/README.md](../archive/legacy-host-cli/README.md) |

**The launcher seam** is "create session containers/Pods through an API". A single host uses the **socket launcher** (`LIMES_LAUNCHER=socket`; `kiri-socket` alias): Docker Engine API over a Unix socket (`LIMES_LAUNCHER_SOCKET`, default `/var/run/docker.sock`), `LIMES_LAUNCHER_PROFILE=kiri|docker|podman`. It creates the agent first and the gateway with `NetworkMode: container:<agent>`, both on `limes-console-net`, deriving state/workspace/human/audit binds from `LIMES_LAUNCHER_HOST_HOME`. Clusters use `LIMES_LAUNCHER=k8s` and Pods; records, labels, console API and gateway lease are identical — only the API the console calls changes.

### Soft stop by launcher

The human's brake is a signal, not a file: `SIGUSR1` makes the host kill the in-flight
command's process group and return exit 130. How that signal reaches `limes` depends on the
launcher:

| launcher | how `POST /api/sessions/{id}/stop` works | `stop_command` capability |
|---|---|---|
| **socket** (single host: Docker, Podman, Kiri) | the agent container runs `limes` as PID 1 (the entrypoint `exec`s it and socket launches pass no `LIMES_DONE_FILE`); the launcher sends `POST /containers/<agent>/kill?signal=SIGUSR1` through the Engine API | true for a running session with a local dir |
| **legacy local host-CLI** (`local`/`kiri`/`docker`/`podman`) | the console and host share a PID namespace; the console checks `host.pid` and sends `SIGUSR1` | true for a running session with a local dir |
| **Kubernetes** (`k8s`) | 501 — a Pod is its own PID namespace; the UI uses the destructive delete (removes the Pod, keeps the record) | false |

`limes stop` on the CLI still uses `host.pid` + `SIGUSR1`, needing a shared PID namespace (a host run, or `deploy/container/run.sh`); see [operations](operations.md#watching-and-steering-a-run). The socket path restores soft stop for single-host console sessions without changing the signal contract; only K8s remains 501.

## Session files: sources, workspace, artifacts

A session can be given uploaded files, one Git repository or a Project, receive human files,
and deliver results on the same copy-on-write model the runtime already uses
([ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md)). The objects under the
session state root, plus the console-side Projects and Git token:

| object | where | written by | read by |
|---|---|---|---|
| **Sources (uploads)** | `<home>/workspaces/<session>/sources/<relpath>` (read-only seed); `file_sessions`/`sources` rows in `<home>/console.db` | console `launcher` workspace helper + `console/db`, once before launch; never the agent | agent via shell (`/work/sources/…`); console read-only |
| **Sources (Git repo, P1b)** | seed root `<home>/workspaces/<session>/` including `.git`; one `sources` row (`kind="git"`, `url`, `ref?`, resolved 40-hex `commit`, `path=""`, `bytes=0`, `sha256=""`); `file_sessions.mode="repo"` | `console/launcher/git.mbt` + `console/db`, once before launch; never the agent | agent via shell in `/work` (`.git` copied to work copy, excluded from `workspace.diff`); console read-only |
| **Projects (P1b)** | `projects` rows in `console.db` (`id`, `name`, `repo_url`, `ref`, `instructions`, timestamps); `project_id` in launch record; `project.md` at `<home>/human/<session>/project.md` | person via `/api/projects`; launcher writes `project.md` (person-authored) for a project session; never the model | console read-only; agent reads `/human/project.md` read-only via shell if it chooses (K8s only when human claim shared); never prompt-injected |
| **Workspace** | `<home>/ephemeral/<session>/work` + `workspace.diff` | host (`limes`) and, through it, the agent | console read-only (bounded tree, preview, download) |
| **Human files** (P1a) | bytes at `<home>/human/<session>/files/<relpath>` (host-owned; dirs `0755`, files `0644` so a different-uid agent can read; read-only `/human` in agent; not private/secret); `human_files` rows in `console.db` | console (`launcher` + `db`) on `POST /api/sessions/{id}/human-files`, for a running session; never the model | agent via shell (`/human/files/…`); console read-only (list) |
| **Artifacts** | `artifacts` rows in `console.db` (`from` ∈ `outputs`/`pinned`/`declared`); snapshot bytes at `<home>/files/<session>/artifacts/<artifact-id>/<relpath>` | console `launcher` workspace helper + `console/db`, copying from work copy/seed; `declared` entries from model-written `outputs/artifacts.json` (model-authored input, host-owned snapshot) | console read-only (list, preview, download) |

**Host file facts are host-owned; human files are a separate data class.** Metadata lives in `console.db`, snapshot bytes under `<home>/files/<session>/artifacts/`; neither is in the agent-writable record. Repo seeds (incl. `.git`) live under `workspaces/<session>/` on the shared session-records claim, not the console PVC, with no token in seed or row. Locally the agent's `/state` bind is read-only; on K8s these stay on the console's own PVC, unseen by the Pod. **Human-file bytes** live at `<home>/human/<session>/files/<relpath>` on the human channel, read-only at `/human` and on K8s on the human claim (`limes-human-channels`); `human_files` rows stay in `console.db`. The console resolves the session before file routes; snapshotting `outputs/` needs `sessions/<id>`.

**Materialize before launch.** `POST /api/sessions` takes uploads (`sources: [{"kind":"upload","upload_id":"…"}]`), **one** Git source (`{"kind":"git","url":"…","ref":"…"?}`) or `project_id`; one source mode only (uploads + Git, or project + sources → 400). The server resolves the session id and materializes seed plus source rows in `console.db` **before** `launcher.start`. Uploads copy to `workspaces/<session>/sources/…`; a repo/project repo is cloned into `workspaces/<session>/` with git (120 s timeout, resolved 40-hex commit, 128 MiB seed cap incl. `.git`); non-empty project instructions go to `human/<session>/project.md` (`0644`/`0755`, read-only at `/human/project.md`; on K8s visible only with a shared human claim). Materialize/clone failure rolls back seed/row/`project.md` and starts nothing; success deletes staging and audits `attach`; launch failure rolls back seed/DB rows (uploads keep staging). `launcher.start` copies the read-only seed into `ephemeral/<session>/work` and mounts it read-only at `/work`.

**Mid-session human files (P1a) are not sources.** No seed, no `sources` row, no restart, no workspace-copy change. `POST /api/sessions/{id}/human-files` (after two-step upload) requires a running session, writes `<human>/files/<relpath>` (dirs `0755`, files `0644` so a different-uid root-bootstrap agent can read; existing human-dir mode preserved; not secret like `0600` DB/upload staging), inserts the `human_files` row (`hf_<24 hex>`) and consumes staging; same name → 409, shared source limits apply, no message. The agent reads `/human/files/…` through a read-only mount via shell only; the model cannot add/overwrite/delete human files or sources.

**Model-declared artifacts are a manifest, not a tool.** Optional `outputs/artifacts.json` in the workspace copy (`{"version":1,"artifacts":[{"path":"…","title":"…"}]}`): a snapshot maps valid declarations to `from: "declared"` (replacing the convention `outputs/` row), tolerantly skips malformed/missing/symlink/outside/duplicate entries, caps the manifest at 256 KiB and entries at `LIMES_MAX_ARTIFACTS`, and excludes the manifest itself. This realizes optional `record_artifact` without an MCP tool or new binary (the toolhost has no workspace mount; a call form is future). Model-authored input; console treats it as data, never instructions; snapshot rows/bytes host-owned.

**Repository sources, Projects, patch and push (P1b).** `git` is a **console control-plane dependency** (`console/launcher/git.mbt`) — not a model tool, Wasm tool or guest import. Console-side token: `LIMES_GIT_TOKEN` → `LIMES_GIT_TOKEN_FILE` → config-directory `git.token` (parent of `LIMES_CONSOLE_SECRETS_DIR`, else `LIMES_CONSOLE_CONFIG_DIR`, else a legacy `LIMES_PROVIDER_KEY_FILE` sibling) → anonymous; `LIMES_GIT_USERNAME` default `x-access-token`; only the `git` child env sees it (never argv, logs, DB, sources, launch records, gateway or agent env), errors/stderr redacted, `LIMES_GIT_TOKEN[_FILE]` filtered from every session child env. URLs `https`/`http`/`file` only (no SSH, no userinfo); refs branch/tag (shallow) or 7–40 hex commit (full clone). **Projects**: person-authored `console.db` rows; a project session clones its repo/ref into its seed and writes `project.md` under `<home>/human/<session>/` (human claim when configured); `project_id` is in the launch record, not a DB FK. **Export**: `GET /api/sessions/{id}/export/patch` (`workspace.diff` attachment; 404 before the host writes it; finished session with no changes gets 200 and an empty attachment). **Push** (`POST /api/sessions/{id}/push`): a person action committing staged changes in the disposable work copy and pushing `HEAD:refs/heads/<branch>` (default `limes/<session>`), no force, same token/env/redaction rules and 120 s timeout; seed, diff and source row unchanged. No PR/`gh`, force push, SSH or model push.

**Local host bridge (P2): browser-orchestrated and host-owned, not a mount.** Local host entries ([ADR 0034](adr/0034-local-host-bridge.md)) run a loopback HTTP bridge the **browser calls directly** with a bearer token handed over only by authenticated `GET /api/host`. The console server stays read-only and spawn-free — only the host entry (`console/src`) starts the bridge — and the server never calls it, opens a host folder or learns a path and reports only `host_bridge: {"url","token"} | null` — never in `/api/health`, `/api/tools`, DB, audit, logs, URLs or session env. The bridge needs no console token or provider key, reads no `console.db`, writes only person-selected files into it; grants are in memory (max 64, oldest evicted); `<home>/host-bridge.json` (`0600`) holds only `{pid,url,origins,started_at}`. **Open a folder…** snapshots the picked folder under deterministic skip/secret rules (VCS/build dirs, symlinks, non-regular/unreadable entries, secret patterns — no override), confirms, then streams files via `POST /api/uploads`/`PUT …/content` staging as ordinary sources; **Save to folder…** plans, confirms overwrites/changed-since-snapshot and writes atomically preserving relative paths and refusing symlink/traversal; snapshot reads re-verify SHA-256 (`409` if changed). **No host mounts, no live sync, no mid-session source change, no arbitrary path from the browser**, no persisted grant/path/destination; K8s/remote consoles keep `host_bridge: null`.

**Writes stay behind the console's store modules; the server writes no files directly, and its DB writes go through `console/repo`.** Remaining main file store + runtime: `console/launcher/{files,human_files,artifact_manifest,git,skills,toolhost}.mbt`; console secret store and tool artifact store: `console/durable/{secrets,tools}.mbt`; structured store: `console/db` behind `console/repo` (next section). Upload bytes stream from server to launcher via `upload_append`; launch/audit/file-fact/human-file/Git-source/registry writes go through `console/repo` → `console/db` from launcher and server, and the server-installed audit sink (`repo.audit_sink()` → core's audit port; `console/core` production code does not import `console/db`). The server's DB writes are project rows (`/api/projects`), tool/build/grant/control-event rows (`/mcp`, `/api/tool-proposals`) and person registry rows (`/api/providers`, `/api/mcp-servers`, `/api/secrets`, `/api/skills`, `/api/toolhost`), plus the provider/MCP/active-tool record loads (`console/repo` readers → core records); secret values go through `console/durable/secrets.mbt`, tool artifacts through `console/durable/tools.mbt`, skill bytes through `console/launcher/skills.mbt`, and the toolhost container lifecycle through `console/launcher/toolhost.mbt`; MCP mutations trigger core's explicit-boundary catalog writes (`console/core/mcp.mbt`; the remaining Phase 3 filesystem debt); other routes read. `check-console-security.sh` allow-lists `console/db` for legacy `.imported` renames; `check-console-layers.sh` enforces the layer rule (`@db` only in `console/db` and `console/repo`; server/launcher direct `@db` 0). `FileLimits` parse from the console env in the launcher; uploads are the one body bypassing the 64 KiB JSON reader. The journal route (`GET /api/sessions/{id}/journal`) is read-only through `console/durable`: it writes nothing, records no audit row and only projects host journal/checkpoint/transcript facts.

### Preview and download security

Same-origin with the bearer token, preview must never execute uploaded content on the console origin. Inline: UTF-8 text/code/markdown/JSON/YAML/CSV (`text/plain; charset=utf-8`, UI-escaped) and raster images (`png`/`jpeg`/`gif`/`webp`, extension + magic bytes). HTML/SVG show as source text; PDFs and everything else download-only (415 unsupported, 413 over `LIMES_MAX_PREVIEW_BYTES`). Downloads carry `Content-Disposition: attachment` and `X-Content-Type-Options: nosniff`; the UI fetches with the bearer header — no token in URLs. Paths are workspace-relative, normalized, never follow symlinks; the tree skips `.git`, `target`, `node_modules`, `_build`, `.mooncakes`, `__pycache__`, `.jj`, bounded by entry count and depth.

**What is unchanged.** Five imports, guest/WIT, gateway, toolhost and session readers are untouched: sources are not injected into the prompt (Freehand: attached is recorded, use is not); the agent works only through `work.execute` (`bash -lc`); a **file session is a shell session** (`allow_shell: true`), and attaching files never ticks that grant — the person ticks **Run commands** explicitly and Create is blocked with a hint until they do (P0.1). A tool-first session cannot read sources or `/human/files/…`; create-with-sources is refused. Launcher grant: `fsRead: true`, `fsWrite = allow_shell` ([ADR 0017](adr/0017-tool-artifacts-and-toolhost.md) update). `GET /api/host` reports `{"files": <bool>, "host_bridge": {"url","token"} | null}` (`files` covers sources, artifacts, human files).

### Kubernetes

Console Pod and session Pod see different volumes unless they share the session-storage claim. With `LIMES_LAUNCHER_STATE_PVC`, the console mounts the claim at `/state/workspaces` and `/state/ephemeral` (plus `/state/sessions`); the Pod's `workspace` volume is that claim, `/work` from `subPath: workspaces/<session>` (read-only), and repo/project seeds (incl. `.git`) live there too. Human-file attach/messages and project instructions use the separate **human claim** (`limes-human-channels`, `LIMES_LAUNCHER_HUMAN_PVC`), `/state/human` in the console and read-only `/human` (`subPath: <session>`) in the Pod; bytes stay there, while `human_files` rows, `projects` and Git rows are in `console.db` on the console PVC. Without the shared human claim, messages and human-file attach are unavailable (501 when the launch record's `human_claim` is missing/mismatched); a project session still starts and writes `project.md` under `<home>/human/`, unseen by the Pod (no separate refusal). Without the claim the Pod keeps `emptyDir`, `GET /api/host` reports `files: false`, and uploads/repo/project/create-with-`sources` are refused 400 . See [local-first](local-first.md#files-and-outputs) and [ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md).


## Storage and trust domains: SQLite WAL plus files

Phase 1 of [ADR 0032](adr/0032-sqlite-wal-control-plane-store.md) gives the console a
structured control-plane store while keeping the session, gateway and byte stores on files.
The split is by **trust domain and writer**, not by convenience:

| domain | where | writer | why there |
|---|---|---|---|
| **console control plane** | `<home>/console.db` (+ `-wal`/`-shm`), SQLite WAL, `0600` | `console/db` via `moonbit-community/sqlite3@0.2.5` (SQLite 3.49.1) — calls go through `console/repo` (domain records and persistence use cases; `@db` appears only in `console/db` and `console/repo`, server/launcher direct `@db` is **0**); the repository-backed audit sink backs core's audit port; `console/core` production code does not import `console/db` or call `@fs`; legacy importer once | launches, `request_id` idempotency, quota/retention inputs, `console_audit` (25 actions), `file_sessions`/`sources` (Git columns)/`human_files`/`artifacts`/`projects` metadata, ADR 0033 `tools`/`tool_builds`/`capability_grants`/append-only `control_events`, and ADR 0035 `providers`/`provider_sessions`/`mcp_servers`/`mcp_server_sessions`/`skills`/`secrets` metadata/`toolhost`; queries and transactions belong in a DB; no secret value or Git token |
| **session record** | `sessions/<id>/` | the session process (`limes`); the agent may write its own record | still files in ADR 0032 Phase 1; the model owns its transcript, two display readers (`crates/session`, `console/session`) share this layout, and `console/durable` reads the journal/checkpoint/transcript read-only for the journal API; ADR 0032 Phase 2 is `session.db` |
| **gateway ledger** | `audit/usage.jsonl` | the gateway, hash-chained | separate evidence chain outside the agent; Phase 2 is `usage.db` |
| **file blobs / human side / secrets / MCP** | `files/<id>/artifacts/`, `uploads/`, `workspaces/` (repo seed + `.git`), `ephemeral/`, `human/` (`human/files/`, `project.md`), `tools/candidates/` + `tools/active/` + `tools/state/` (managed-toolhost idempotency facts), `skills/` (imported skill bytes), MCP catalogs, `<secrets_dir>/<sec_…>` (console secret store), config/keys (`git.token`) | `console/launcher` (`files.mbt`/`human_files.mbt`/`artifact_manifest.mbt`/`git.mbt`/`skills.mbt`/`toolhost.mbt`: remaining main file store + runtime) / `console/durable` (`retention.mbt` sweep of `ephemeral/`, `mcp_catalog.mbt` derived MCP catalogs, `secrets.mbt` **full secret store** read/write/delete/health, `tools.mbt` **tool artifact store + manifest validation + candidate read + active-dir sync**, read-only usage-ledger reads, journal facts) / host / gateway; toolhost reads `tools/active` and its own state file, writes `tools/state/idempotency.json` only | bytes belong in files; human channel written by console/host, read-only to agent; MCP control merges DB `mcp_servers` + active DB tools + `limes_control` into an agent-read derived catalog; secret values and `git.token` never in a DB or session; tool candidates are authoritative artifact bytes and `tools/active` is a derived outbox-backed projection (durable, waves 5–6), read by the toolhost read-only |

The **P2 local host bridge** (local hosts only) sits outside these trust domains: grants live in bridge memory and `<home>/host-bridge.json` (`0600`) is host-side state with only `{pid,url,origins,started_at}` — no token, path, grant or destination; not in `console.db`, audit, backups or the agent's reach; no console token or provider key; writes only person-selected files into the picked folder (see [Session files](#session-files-sources-workspace-artifacts)). K8s/remote consoles never start one.

`console.db` tables: `meta`; `launches` (`record_json`, indexed `ts`/`session`/`request_id`, append-only triggers, optional `project_id`); `console_audit` (append-only, 25 actions, schema-v6 `detail` target JSON; read via `GET,HEAD /api/audit`, ADR 0036); `file_sessions` (`files`/`empty`/`repo`); `sources` (uploads or one Git row `url`/`ref`/`commit`); `projects`; `human_files`; `artifacts` (`from` ∈ `outputs`/`pinned`/`declared`); ADR 0033's `tools`, `tool_builds`, `capability_grants` and append-only `control_events` (six actions, separate from `console_audit`); ADR 0035's `providers`, `provider_sessions`, `mcp_servers`, `mcp_server_sessions`, `skills`, `secrets` (metadata + fingerprint only) and singleton `toolhost`; the schema-v7 `outbox` (`id`, `created_at`, `fact_kind`, `fact_id`, `action`, `target`, `attempts`, `status` ∈ `pending`/`done`/`failed`, bounded `last_error`, fixed `detail_json`; `(status,id)` index; no secret/credential/value; rows not pruned yet). `request_id` is not unique (stop copies repeat it); replay picks the newest. `user_version = 7`; v2 added `human_files` and `artifacts.from='declared'`, v3 Git columns/`mode='repo'`/`projects`, v4 the four tool tables (one live name, unique `(name, version)`, one live grant per tool), v5 the seven registry tables (created empty; no v4 file-registry import), v6 `console_audit.detail` (ADR 0036; rows/triggers preserved), v7 the `outbox` table/index (ADR 0037 wave 4; rows/triggers preserved). Migrations preserve rows; fresh DB ends at v7; older console refuses newer DB; importer still imports only `outputs`/`pinned` rows. Full schema: [ADR 0032](adr/0032-sqlite-wal-control-plane-store.md), [ADR 0035](adr/0035-person-console-registries-and-toolhost.md), [ADR 0036](adr/0036-console-audit-detail.md), [ADR 0037](adr/0037-durable-and-sqlite-layers.md).

**WAL and durability.** On open: `journal_mode=WAL` (verified; a filesystem refusing WAL is a clear startup error, never a silent fallback), `synchronous=FULL`, `foreign_keys=ON`, `busy_timeout=5000`, `wal_autocheckpoint=1000`. WAL needs a **local POSIX filesystem**: no NFS/SMB/RWX; Windows/Kiri needs a WSL ext4/Kiri volume, not a DrvFs bind mount. WAL gives concurrent readers with one writer; the console stays single-replica. On K8s the DB is on the console's own `limes-console-state` PVC, so K8s stays single-node in Phase 1; multi-node/HA is Phase 3 (Postgres), not a shared WAL file.

**Ownership and write reach.** `console/db` is the SQLite adapter and the only SQLite caller, via `moonbit-community/sqlite3@0.2.5` (Apache-2.0; SQLite 3.49.1; native+wasm; transitive `moonbitlang/async` 0.22.7→0.22.11), statically linked; it owns schema, migrations and the one-time legacy importer. `console/repo` (ADR 0037 Phase 3) owns the control-plane persistence use cases and domain records, plus the outbox read/mark/count use cases (`outbox.mbt`; no public enqueue); `console/server` and `console/launcher` call `@repo`, and their production files contain **0** direct `@db` references. `console/db` writes the schema-v7 outbox row inside the six MCP/tool/toolhost fact transactions (same `BEGIN IMMEDIATE`), so an outbox insert failure rolls the fact back and a failed/missing/rolled-back mutation enqueues nothing; only the DB adapter enqueues. `console/core` production files do not import `console/db` and are **filesystem-free**: core owns domain records, validation and ports — the audit sink (`ConsoleAuditSink`, installed with `repo.audit_sink()`), the MCP catalog sink (`McpCatalogSink`) and the secret-read port (`SecretReadPort`, both installed by the server over `console/durable`). `scripts/check-console-layers.sh` allows `@db`/`limes/console/db` only in `console/db` and `console/repo` (server/launcher manifests keep `console/db` only in test-only blocks), keeps core off both, fails if the server/launcher counts rise above **0/0**, and fails if production core calls `@fs`; it walks **94 production files / 8 manifests** (wave 4 added `console/db/outbox.mbt`, `console/repo/outbox.mbt`, `console/server/outbox.mbt`; wave 5 moves `tools.mbt` from launcher to durable and removes launcher `secrets.mbt` as `console/durable/secrets.mbt` already existed: net −1) and prints 7 `ok` lines. The static musl link (8,702,400 bytes at v0.20.0) prints the expected `unixDlOpen` and `statx`/`getaddrinfo` warnings. Tool artifact files are written by `console/durable/tools.mbt` under `<home>/tools/` (candidates + active; atomic replace; active removed on revoke; wave 5 moved the store and manifest validation out of the launcher), and secret values by `console/durable/secrets.mbt` under `<secrets_dir>/<sec_…>` (`0600` files, `0700` dir; atomic replace; idempotent delete); `console/server` calls `@durable` for both (registries, tool control, mcp registry). The toolhost reads `<home>/tools/active` and its own `<home>/tools/state/idempotency.json` (mounted at `/state` by the managed local container), writes only that state file, and **never reads or writes `console.db`**; the console is the single DB writer. Outbox rows and the reconciler never start or stop a toolhost: a `save_toolhost` row triggers only derived-catalog materialization (the `served` URL in the catalog changes when the stored toolhost row does), never a container action. `git` is a console-image control-plane dependency (`console/launcher/git.mbt`), not a package, tool or guest import; the credential boundary is unchanged. See [ADR 0032](adr/0032-sqlite-wal-control-plane-store.md), [ADR 0037](adr/0037-durable-and-sqlite-layers.md), [console/README.md](../console/README.md).

The DB is host-owned and outside the agent's write reach: locally the agent binds `/state` read-only and only `sessions/<id>/` + `ephemeral/<id>/` read-write; on K8s the DB is on the console's own PVC, never in a session Pod. Session records stay model-writable; the Freehand "host facts are host-owned" rule holds because console facts are in the DB/snapshots, not the agent-writable record.

**Legacy migration.** On first open, one `BEGIN IMMEDIATE` transaction imports `launches.jsonl`, `console-audit.jsonl` and `files/<session>/{sources,artifacts}.json`, skipping torn/malformed entries, then best-effort renames each consumed file to `<name>.imported` (warning only on rename failure); `meta['legacy_imported']='1'` prevents re-import. New sessions never write those files. A failed import rolls back, leaves the flag unset; rollback to the file-based console is manual (restore a pre-migration backup, or rename `.imported` files back with the console stopped). Back up with SQLite `.backup`/`VACUUM INTO`, or stop-and-copy DB + `-wal`/`-shm`; never copy only the DB while it runs.

**Phase 2/3 (ADR 0032).** Per-session `session.db` and gateway `usage.db` are ADR 0032 Phase 2.
Postgres for multi-node/HA is ADR 0032 Phase 3. These are separate from the ADR 0037
storage-layer phases below.

## Storage layers: durable facts and the SQLite control plane

The stores above are the current facts; [ADR 0037](adr/0037-durable-and-sqlite-layers.md) sets
the **target** layered ownership, ports and durable-first protocol for how they grow. Durable
writers stay outside the console and own their facts. The **implemented console dependencies
today** (package imports, 2026-12-27) are:

```mermaid
flowchart TB
  subgraph CONSOLE["Console packages — implemented imports (2026-12-28)"]
    SRC["console/src<br/>host entry · composition"]
    SERVER["console/server<br/>HTTP · auth · composition · outbox API/reconciler"]
    CORE["console/core<br/>domain records · validation · ports<br/>audit / catalog / secret-read · no @fs"]
    REPO["console/repo<br/>repositories · domain records · outbox read/mark"]
    DB["console/db<br/>SQLite adapter — only SQLite caller<br/>schema v7 · outbox"]
    DUR["console/durable<br/>read model + durable file adapters<br/>catalogs + tool active dirs (both outbox-backed) · retention · usage read · secret store · tool artifact store"]
    RUNTIME["console/launcher<br/>runtime + remaining main file store"]
    SESSION["console/session<br/>session read model"]
    SRC --> SERVER
    SRC --> CORE
    SRC --> RUNTIME
    SRC --> DUR
    SERVER --> CORE
    SERVER --> DUR
    SERVER --> REPO
    SERVER --> RUNTIME
    SERVER --> SESSION
    RUNTIME --> REPO
    REPO --> DB
    REPO --> CORE
    SERVER -. "installs audit / catalog / secret-read ports" .-> CORE
    SERVER -. "explicit boundary + reconciler: catalog materialization; outbox done/failed via @repo" .-> DUR
    REPO -. "outbox read/mark/count; enqueue inside fact tx" .-> DB
  end
  subgraph DURABLE["Writers and stores outside the console packages"]
    HOST["crates/host<br/>sessions/ID/journal · checkpoints · transcript"]
    GW["gateway<br/>audit/usage.jsonl"]
    TH["limes-toolhost<br/>tools/state/idempotency.json"]
    DBF[("console.db (state root)")]
    FILES[("state-root files · mcp/ · audit/ · tools/ · skills · human")]
  end
  DUR -. "read-only host facts" .-> HOST
  DUR -. "reads usage/secret files" .-> FILES
  DUR -->|"writes catalogs · removes ephemeral/"| FILES
  RUNTIME -->|"Engine API / K8s"| HOST
  RUNTIME -->|"file bytes"| FILES
  DB --- DBF
  TH -->|"writes own state"| FILES
  GW -->|"usage ledger"| FILES
```

**Target vs implemented.** ADR 0037's target makes `console/core` own ports for the
control-plane repositories, durable facts and runtime, with adapters implementing them. Today
core holds three ports: the **audit sink** (`ConsoleAuditSink` → `repo.audit_sink()`), the
**MCP catalog sink** (`McpCatalogSink` → `console/durable/mcp_catalog.mbt`) and the
**secret-read port** (`SecretReadPort` → `console/durable/secrets.mbt`); `console/server` wires
all three in `build_state`. `console/durable` also owns the retention sweep, the read-only
journal/usage facts, the **console secret store** (read/write/delete/health), the **tool
artifact store** (manifest validation + candidates/active + candidate read + active-dir sync);
`console/server` still calls `console/repo` and `console/durable` directly; `console/launcher`
calls `console/repo` and still owns the remaining main file store; the repository/runtime/
durable ports for the remaining file/store operations remain target work. Wave 5 moves the
secret store and tool artifact store to `console/durable`; server registries call durable for
secret write/delete/is_secret_id, and tool control/`mcp_registry` call durable for the tool
store, candidate read and `tools_active_nonempty`. Wave 4 adds the first Phase 4 slice for the
MCP catalog projection: `console/db` writes a `refresh_mcp_catalogs` outbox row inside the six
fact mutations' transaction, `console/repo` exposes outbox read/mark/count use cases, and
`console/server` owns the facts API, explicit-boundary materialization/marking, the
person-triggered reconciler and the startup report (no background/automatic reconciler; the
startup explicit boundary may resolve open refresh rows before reporting the rest). **Wave 6**
adds the second Phase 4 projection — tool active directories (`sync_tool_active`): activation/
revoke commit two outbox rows in one transaction; `activate_tool`/`revoke_tool` are the only
double-enqueue mutations; revoke is DB-first; server/startup/reconciler sync active dirs from
DB active tools + candidates, and the startup explicit boundary runs that sync before the
existing lazy toolhost rule before reporting remaining rows. The target dependency diagram is in
[ADR 0037 §1](adr/0037-durable-and-sqlite-layers.md#1-target-layers-and-dependency-direction).

| fact | sole writer | store |
|---|---|---|
| model memory / transcript | the model | `<session>/memory/transcript.json` — not evidence |
| session record, journal, checkpoint | host (`limes`) | `sessions/<id>/`; `console/durable` reads journal/checkpoint/transcript read-only (`GET /api/sessions/{id}/journal`) |
| launches, `request_id`, audit, file facts, Projects, tool/registry rows | console, through `console/repo` → `console/db` | `<home>/console.db` (schema v7; WAL) |
| outbox rows (derived-projection work: fact kind/id, action, target, attempts, status, bounded last_error, fixed reason detail) | `console/db` inside the fact's transaction: `refresh_mcp_catalogs` rows for six MCP/tool/toolhost mutations, plus `sync_tool_active` rows on `activate_tool`/`revoke_tool` (two rows each); transitions through `console/repo` outbox use cases | `<home>/console.db` `outbox` table (schema v7; not pruned yet) | `console/repo` → `console/server` explicit-boundary marking/sync, `GET,HEAD /api/outbox`, `POST /api/outbox/reconcile`, startup warning; never the model/toolhost |
| gateway usage ledger | gateway | `<home>/audit/usage.jsonl` (hash-chained); `console/durable` reads it for the spend quota |
| toolhost idempotency state | toolhost | `<home>/tools/state/idempotency.json` (managed container: `/state`) |
| file bytes, snapshots, seeds, skills, human files | console stores (launcher **remaining main file store** today; `console/durable` file-store target pending) / host for work copy | `files/`, `workspaces/`, `ephemeral/`, `human/`, `skills/` |
| tool candidates/active (`tools/candidates/<tool_id>/`, `tools/active/<name>/`) | `console/durable/tools.mbt`: candidates are authoritative artifact bytes (stored at proposal; read/verified by durable for grant + sync); `tools/active` is a derived projection synced from DB active tools + candidates (`sync_active_tools`) at activation/revoke/startup/reconciler boundaries; `console/server` calls durable; toolhost reads `tools/active` read-only | `<home>/tools/` — active dirs derived, never authority; outbox-backed (`sync_tool_active`, wave 6); last-good preserved on per-tool failure; failed fact visible; no candidate deletion |
| ephemeral workspace copies | removed by `console/durable/retention.mbt` (age sweep only; `sessions/` never in scope) | `<home>/ephemeral/` |
| secret values | console secret store (outside `<home>`); **sole owner `console/durable/secrets.mbt` (wave 5: write/delete/read/health)**; writes only from the person registry API, reads via core `SecretReadPort` → `secret_read_sync`/`secret_health` | `<secrets_dir>/<sec_…>` — never in `console.db` or durable JSON |
| derived MCP catalogs + tool active dirs, skill index, diff | `console/durable/mcp_catalog.mbt` via core `McpCatalogSink` (content built by core from DB rows), at explicit boundaries or by the person-triggered reconciler when signature changed or an open `refresh_mcp_catalogs` row exists; tool active dirs via `console/durable/tools.mbt::sync_active_tools` at activation/revoke/startup/reconciler boundaries (`sync_tool_active`); host (skill index, diff) | files — derived, never authority; outbox rows/API are facts; startup may sync active dirs before the lazy toolhost rule |

**What is implemented.** Phase 1 of ADR 0037: console continuation (person-initiated only;
socket launcher only — K8s and legacy local refuse it, and create never resumes) calls the
host's explicit `--resume` with the new message as task; the host builds the factual briefing
(original task from the first `session.started`, unknowns stay unknown, no retry/replay advice,
no auto-resume/retry) and a legacy session with no journal proceeds with the new task while
stating that no journal exists (bare `--resume` with no task still errors); the managed
toolhost mounts `<home>/tools/state` (0700) rw at `/state` with
`LIMES_TOOLHOST_STATE=/state/idempotency.json`, runs as the launcher user (root bootstrap
chowns; rootless Podman `keep-id`; an older container without this config is replaced) so
idempotency survives recreate, still with no auto-retry; `console/core` production code imports
no `console/db` (domain records + audit sink port installed by the server).

**Phase 2 read model (landed 2026-12-27):** `console/durable` reads the host's
`journal.jsonl`, `checkpoints/latest.json` and `memory/transcript.json` tolerantly and verifies
the journal hash chain and checkpoint (`verified`/`stale`/`missing`/`invalid`, lagging vs
ahead, `events_after_checkpoint`, unknowns, waits/task counts, warnings); the newest 200 events
are returned while the summary/checkpoint cover the whole journal. `GET /api/sessions/{id}/journal`
is GET-only (`405 Allow: GET` otherwise), auth-before-404, 400 on malformed ids, the same 404
as `/events`, `200 available:false` for a launch-only record, and returns exactly
`{session, available, events, summary, checkpoint, warnings}`. It is read-only, records no
audit row, returns no token and has no model route/prompt; a stale checkpoint or unknown start
is a fact, never advice. The remaining main file store is **still in `console/launcher`** (Phase 2
remainder).

**Phase 2 file-store extraction, first slice (landed 2026-12-28, wave 5):** the console secret
store (read/health + write/delete in `console/durable/secrets.mbt`) and the tool artifact store
(manifest validation + candidate/active materialization/removal in `console/durable/tools.mbt`,
moved out of `console/launcher/tools.mbt` with its 6 tests) are owned by `console/durable`.
`console/server/registries.mbt` calls durable for secret write/delete/is_secret_id;
`tool_control.mbt` calls durable for the moved tool-store symbols/types/constants, and
`mcp_registry.mbt` calls `durable.tools_active_nonempty`. `console/launcher/secrets.mbt` and
`console/launcher/tools.mbt` (and their tests) are removed; the launcher no longer writes
secret values or tool artifacts and imports durable only test-only. Secret behavior/error
sentences and the tool-store public API are preserved (`0600`/`0700` secret files and atomic
replace; `0755`/`0644` tool dirs/files, atomic `.tmp`/`.old` active replacement, symlink/path/
digest/size checks). Production durable imports no core/repo, uses no SQLite and spawns nothing
(`@afs` async fs + `x/crypto`; `async/process` and launcher's durable import are test-only).
`scripts/check-console-security.sh` now scans `@fs.` and `@afs.` writes and allows durable writes
only in `{retention,mcp_catalog,secrets,tools}.mbt`; the gate walks **94 production files / 8
manifests** (net −1: launcher lost two files, durable gained `tools.mbt` while `secrets.mbt`
already existed). Freehand: durable is the sole secret-value owner (person-action writes,
core-port reads; no value in DB/audit/logs/argv/catalog/errors), and tool candidates/active
remain host-owned derived files the model cannot write directly (validation/policy/grants and
enable/disable stay server/core facts; the toolhost reads `active/` read-only). At wave 5 the
tool active dirs were not yet outbox-backed; **wave 6 adds that projection** (below), while the
remaining main file store (uploads, sources, workspaces, snapshots, declared-artifact manifest,
human files, Git seeds/projects/push, skill bytes/Git import) stays in `console/launcher`.

**Phase 4 second projection — tool active-directory outbox + DB-first revoke (landed 2026-12-28, wave 6):**
the outbox now tracks two derived projections in schema-v7 rows: `refresh_mcp_catalogs`
(`mcp/catalogs`) and `sync_tool_active` (`tools/active`; new constants in db/repo). `activate_tool`
and `revoke_tool` enqueue **two rows each in one transaction** (refresh then sync; a failed
insert rolls the tool/grant/revocation back); the other four mutations still enqueue one refresh
row. `console/durable/tools.mbt` adds `read_tool_candidate_artifact` (id/lstat/size/UTF-8/
manifest/digest checks; no symlink following; no writes) and `sync_active_tools` (full idempotent
sync from DB active tools + candidates: requires candidate manifest name == desired DB name
(mismatch = per-tool error, last-good preserved), removes stale/orphan/hidden entries first,
materializes desired tools atomically with 0755/0644, joins per-tool errors, preserves
last-good dirs, refuses symlinked roots; empty specs create no dirs and empty an existing
active root, including manually placed entries). Server `mcp_registry.mbt`
adds `load_active_tool_specs`/`sync_tool_active_dirs`/`refresh_tool_active_dirs` plus the
package-level process-local `@async.Mutex` `tool_active_lock`; `tool_control.mbt` reads
candidates through durable for operator grant (server direct candidate `@fs` reader removed),
runs the full sync after committed activation/auto-activation, and revokes **DB-first**
(`repo.revoke_tool` before active-dir work; DB failure leaves the dir/500; committed revoke with
sync failure returns 200, DB revoked, catalog removes it when its refresh succeeds, failed sync
row repaired later). **Concurrency:** grant, auto `propose_and_activate`, revoke, the reconciler
`sync_tool_active` group and startup refresh all acquire `tool_active_lock` before their
status/live check and hold it across candidate/pre-materialize, the DB commit + two outbox rows,
the durable sync and the `sync_tool_active` marks; a concurrent double grant serializes to one
200 / one 409, a stale DB snapshot cannot overwrite a newer commit, and failed-activation
rollback is a DB-derived refresh (no blind `remove_active_tool`), preserving other active tools
and removing the pending orphan. The lock is process-local (one console process/home; no
cross-process coordination).
`outbox.mbt` reconciles `sync_tool_active` (DB active tools → durable sync → marks only the
group's ids; load/sync failure = failed fact 200; only outbox-table errors 500; no DB facts/
grants/toolhost/audit/journal, no toolhost start/stop); both actions run at most once per batch.
Startup runs `refresh_tool_active_dirs` **before** the existing lazy toolhost start/refresh
check, then the old lazy rule (which may start the managed toolhost when DB-active tools remain
on the socket backend; sync itself never does), provider reload, catalog refresh, and the startup
report; fresh-home baseline stays one done toolhost row and no `tools/`/`tools/active` dirs.
Warning text now ends `retries host-owned projection writes (MCP catalogs, tool active dirs)`.
Schema stays **v7**; an older wave-5 v7 console treats `sync_tool_active` as an unknown action
failed fact and does not maintain active dirs. Freehand: DB active rows decide the desired set;
candidates are authority; active dirs derived/non-authoritative; outbox rows/`last_error` are
person-token/console-log facts (may name catalog/active/candidate path; no secret/argv); model
cannot write the store and gets no new route/prompt/tool/capability; no auto-enable/grant/
capture/adopt/resume/replay; no background loop. Residual risks: a persistently failing revoke
dir removal can leave a stale dir that a hot-reloading toolhost may still serve until a
boundary/reconcile succeeds (catalog no longer advertises it when its refresh succeeds; failed
fact visible); if removal keeps failing, startup sync also fails and the lazy rule may still see
the stale dir; last-good bytes for a DB-active tool may be served while its candidate read
fails; `tool_kind` treats non-not-found lstat errors as absent (host FS EACCES/EIO edge, a sync
could mark done with inaccessible remnants); candidate read is lstat-then-read (host-tamper
TOCTOU); the toolhost scans hidden/symlinked entries (pre-existing). The old "remove active dir
before DB revoke" gap is replaced by DB-first + visible repair. Tests (+16 over wave 5: db +1,
repo +1, durable +5, server +9; includes concurrent double grant → one 200/one 409 and failed
grant DB-derived rollback): db 58, repo 3, durable 42, server 104; console 560, native 622,
MoonBit total 849; shell 1931/Node 151 unchanged; production files 94; layer gate 7 `ok`/94/8;
security gate 6 ok/94; no new package/route/audit/interface/schema.

**Phase 3 repository layer + core filesystem closure (landed 2026-12-27):** `console/repo`
holds domain records and persistence use cases; server/launcher call it, so direct `@db` in
`console/server` and `console/launcher` is **0/0** (was **131** / **28**) and
`@db`/`limes/console/db` appear only in `console/db` and `console/repo` (server/launcher keep
`console/db` only in test-only manifest blocks). The remaining core filesystem access is
closed: `console/core` production code is **filesystem-free** — the retention sweep moved to
`console/durable/retention.mbt` (driven by the server's retention API and `console/src`'s
periodic task), the usage-ledger read to `console/durable/usage_ledger.mbt` (core keeps the
pure sum), MCP catalog writes to `console/durable/mcp_catalog.mbt` behind core's
`McpCatalogSink`, and secret read/health to `console/durable/secrets.mbt` behind core's
`SecretReadPort` (wave 5 also moves write/delete there; launcher `secrets.mbt` is gone).
`scripts/check-console-layers.sh` enforces the SQLite/core/@db rules plus core's no-`@fs` rule
(7 `ok` lines, **94 production files / 8 manifests**), holds the server/launcher ceilings at
0/0, and keeps core and durable off `@db`. The Postgres seam and the target core-held
repository/runtime ports for the remaining file/store operations are still Phase 3 work; tool
manifest validation moved to durable with its store (rather than core) and is tracked as
policy/validation placement debt.

**Phase 4 first vertical slice — schema v7 outbox + MCP catalog reconciler (landed 2026-12-27, wave 4):**
`console.db` moves to **schema v7** with a transactional `outbox` table/index (v6→v7 only adds
the table/index and preserves rows/triggers; fresh DB ends at v7; older consoles refuse v7).
`console/db` enqueues one `refresh_mcp_catalogs` row (`fact_kind` `mcp_server`/`tool`/`toolhost`,
fact id, target `mcp/catalogs`, fixed reason detail, status `pending`) inside the same
transaction as six facts: `upsert_mcp_server`, `delete_mcp_server`,
`set_mcp_server_allowlist`, `activate_tool`, `revoke_tool`, `save_toolhost`; upserts/allowlist
re-sets/toolhost saves enqueue conservatively even when stored values are unchanged (idempotent
materialization), a missing delete or rolled-back DB transaction enqueues nothing (a failed
server request can leave a pending row from an intermediate write, resolved at the next
boundary), and a failed outbox insert rolls the fact back. `console/repo/outbox.mbt` exposes
read/mark/count use cases (no public enqueue; repo now has 3 tests); outbox rows carry no
secrets and are not pruned yet. `console/server/outbox.mbt` adds
`GET,HEAD /api/outbox` (status default `open`, limit 50/max 200, summary always, status/limit
`400`, auth/`405`/`Allow` as other routes, detail parsed tolerantly) and the strictly
person-triggered `POST /api/outbox/reconcile` (limit 20/max 100; open rows `id ASC`, grouped by
action; materialize MCP catalogs once per batch; mark ids `done`/`failed`; unknown actions are
failed facts; `200` facts even when a row fails, `500` only on **outbox-table** read/mark
errors — a registry/effective-control load failure or catalog write failure is a failed fact
with `200`; idempotent for the produced action; no audit row; no model route/prompt; no
facts/grants/toolhost/session changes; never reads journal/checkpoint; no background/automatic
reconciler). `refresh_mcp_registry` materializes when the effective control signature changed
**or** an open `refresh_mcp_catalogs` row exists (so an enqueued row forces an actual write and
repairs a deleted catalog), advances `state.mcp_signature` only after success, marks rows
done/failed, and with unchanged signature + zero open rows does no file I/O. A materialization
failure warns, leaves the signature unadvanced and marks open rows failed; the global and
per-session writes are both attempted and joined, so a partial failure may leave one new file
(catalogs are non-authoritative; the next boundary repairs). **Startup runs the existing
explicit-boundary refresh**, which can materialize catalogs and resolve open refresh rows, and
then warns when pending+failed > 0; it never calls the reconcile API. A fresh home records one
`toolhost` outbox row at startup and marks it done. **Wave 4 covers the MCP catalog projection; wave 6 adds the tool active-directory projection**
(above); other cross-store writes keep explicit-boundary materialization + rollback-on-known-
error. After wave 6 the old tool-revoke pre-DB removal gap is replaced by DB-first + outbox
repair; the pre-existing toolhost start/stop-before-row gap remains outside the outbox, and a
persistently failing active-dir removal remains a stale-dir residual risk.

**Still debt, stated honestly:** the **remaining main file/blob store** (uploads, sources,
workspaces, snapshots, declared-artifact manifest, human files, Git seeds/projects/push, skill
bytes/Git import) still lives in `console/launcher`; waves 5–6 moved the secret store, tool
artifact store and tool active-dir projection to durable/outbox, so the launcher is smaller but
**not yet runtime-only**. Tool manifest validation lives in durable rather than core
(policy/validation placement debt). Other cross-store projections still have no outbox row
(uploads/sources/workspaces seeds, snapshots, human files, Git seeds, skills bytes/enable
state); the toolhost start/stop-before-row gap remains; a persistently failing revoke dir
removal is a stale-dir residual risk; outbox rows are never pruned and there is no outbox UI or
background/automatic reconciler; no journal/checkpoint browser UI (API only); the Postgres
seam and remaining target ports; `session.db`/`usage.db` (ADR 0032 Phase 2) and Postgres
(ADR 0032 Phase 3) are separate. The phase list is
[ADR 0037](adr/0037-durable-and-sqlite-layers.md) §5–§6.

**Durable-first, outbox and reconcile (Phase 4; two projections — MCP catalogs and tool active dirs).**
The target rule is that a logical change writes its owning durable fact first, then materializes
derived files at an explicit boundary; a crash after the fact should leave the fact intact and
the projection visibly pending. Waves 4/6 implement this for **derived MCP catalogs and tool
active directories**: tool activation/revoke commits the fact + grant/revocation + both outbox
rows in one SQLite transaction (revoke DB-first); explicit boundaries (activation/revoke/startup;
startup syncs active dirs before the existing lazy toolhost rule) and the person-triggered
reconciler sync active dirs and materialize catalogs, then mark rows done/failed; startup reports
any rows still unresolved (no background retry loop); startup sync itself never starts/stops a
toolhost. Remaining projections (skill index, workspace diff, snapshots, seeds, human files)
have no outbox row yet; a failure there is warned and regenerated at the next explicit boundary,
and a crash between DB and file steps can still leave them missing/stale. The reconciler writes
only idempotent **host-owned storage** — never task/tool/LLM calls, never auto-adopt/rewrite/
retry/resume, never a policy/grants/enablement change. Full guardrails:
[ADR 0037 §Freehand check](adr/0037-durable-and-sqlite-layers.md#freehand-check).

**Freehand check (ADR 0037).**

- **What stays with the model/person:** the task; whether to continue; what an `unknown`
  operation means; whether to inspect, retry, ask or stop; which facts/files/skills to read;
  the model's own memory. A briefing or journal view is input, never an instruction.
- **What the environment enforces:** one writer per fact, DB/durable ownership and mounts,
  read-only journal/checkpoint facts, secrets outside `console.db`/durable JSON (wave 5: the
  durable secret store is their sole owner — writes only from the person-authenticated registry
  API, reads only via core's `SecretReadPort` for leases and discovery), the toolhost's
  no-DB/no-key boundary, tool candidates as authoritative artifact bytes and `active/` as a
  derived outbox-backed projection synced only at explicit validated boundaries or by the
  person-triggered reconciler by `console/durable/tools.mbt` (the model cannot write the store;
  the toolhost reads `active/` read-only; DB active rows decide the desired set; last-good
  preserved on per-tool failure; candidates never deleted), core's filesystem-free gate, and the
  layer gate. Startup's explicit boundary may sync active dirs before the existing lazy toolhost
  rule; sync itself never starts/stops a toolhost. It records and displays observations; it does
  not choose the next action.
- **Facts versus policy:** resume count, started/finished/**unknown**, checkpoint
  `verified`/`stale`/`missing`/`invalid`, waits, toolhost outcomes, launch/audit rows and outbox
  row status (`pending`/`failed`/`done`), attempts and bounded `last_error` are facts. There is
  no replay-safe classification, retry advice, ranking or automatic next action; derived files
  are explicit-boundary/person-triggered projections, never authority. The reconciler is
  person-triggered and retries only idempotent host-owned projection writes (MCP catalogs and
  tool active dirs); the startup explicit boundary may sync active dirs and materialize derived
  catalogs and resolve open rows for either action, then reports the rest; there is no
  background loop or automatic reconciler, and never a task/tool/LLM retry or
  auto-resume/replay. Other cross-store projections are not outbox-backed yet.
- **What the model can see:** its task, the factual recovery briefing and journal facts
  (CLI/file access or the briefing), its workspace, transcript and mounted inputs, and
  explicit-boundary catalogs/skill index. No outbox row or `last_error` is exposed through a
  model route, prompt, tool, capability or catalog; the outbox API is person-token only and
  adds no new mount. Locally the agent gets `<home>` read-only at `/state`; `console.db` is
  `0600` there, so its readability follows the existing uid/permissions and mount boundary
  (ADR 0032), not an outbox-specific gate. The agent never gets secret values, audit internals,
  outbox/reconciler internals or host paths from the outbox; `last_error` may name the failed
  catalog or active/candidate path and is visible only to the person-token API/console log. The
  secret store is
  outside `<home>` and never mounted into the agent; tool candidates/active are host-owned and
  the model's only input is its ephemeral work copy and the existing proposal/control route
  (no new route/prompt/capability in wave 5). The HTTP journal API
  (`GET /api/sessions/{id}/journal`) and the outbox API (`GET /api/outbox`,
  `POST /api/outbox/reconcile`) are **token-holder routes**, not model routes or prompts. The
  startup outbox warning is console log output, not model-visible guidance.
- **Guardrails:** no auto-resume/retry/replay, no auto-enable/disable/grant/capture, no
  auto-adopt/repair; `unknown` stays unknown and a stale checkpoint is a fact; secrets stay out
  of DB/durable JSON and are never logged/argv/catalog; the DB is not a task queue, planner or
  scheduler; `console/repo` holds no task policy (only persistence guards), spawns nothing,
  writes no files and never reads secrets/keys; `console/durable` writes only the derived MCP
  catalogs, removal of old `ephemeral/` copies, the console secret store (read/write/delete/
  health) and the tool artifact store (candidates/active) from wave 5, reads the host
  journal/usage files read-only, and never writes/repairs journal or checkpoint facts.
  `console/core` writes no files and keeps only ports/policy/records.

## The control plane: three doors, one data model

The runtime has no interface of its own. `limes` runs one root session and writes it to disk; everything that *drives* a session reads that directory and adds what a file cannot — a way to talk back. Three doors differ only in what they need:

| door | what it is | needs a service | can start a session |
|---|---|---|---|
| terminal | `limes run` and `watch` / `say` / `stop` | no — the files are enough | yes, `limes run` |
| browser | `ui/`: one static ES module (MoonBit + luna) served by the console, mounted once and updated fine-grained through `components.mbt`; includes the person **Proposals** view over `/api/tool-proposals`, the **Providers / MCP / Skills / Toolhost / Secrets / Retention** views, and the session provider control | yes: a console process and a token | yes, `POST /api/sessions` |
| API | the console (`limes-console`), JSON over HTTP | yes: a console process and a token | yes, through a `Launcher` |

The browser never touches the disk: bytes served from the console plus `fetch` to `/api/*`. The terminal never touches the network: the same binary that runs the session. The asymmetry is deliberate — a browser cannot be given a filesystem, and a daemonless machine still needs to inspect a run. The console is single-person: one shared bearer token (`LIMES_CONSOLE_TOKEN`) authenticates every `/api/*` request, `LIMES_PERSON_LABEL` (default `person`) labels the person on owner/audit fields, the token holder sees every session under the console's home, and owner fields are attribution, not access control.

**One data model, including how the session was approached.** A session is a directory (`$LIMES_HOME/sessions/<id>/`) owned by one process at a time (`flock`); console facts live beside it in `<home>/console.db` (Phase 1, ADR 0032), moving to a per-session `session.db` only in Phase 2. `meta.json` carries `harness` plus component digest, and `log/tasks/index.jsonl` records each delegated task's harness; both surface via `subtasks` on session detail and are rendered. Two readers *display* the directory: Rust `limes-session` (terminal, `limes watch`) and MoonBit `console/session` (console API, browser timeline); both parse the same layout, so a format change touches two readers plus the host parser (`crates/host/src/sessions.rs`, which locks and writes `meta.json`). [ADR 0010](adr/0010-moonbit-console.md) records the split; [ADR 0023](adr/0023-two-readers-one-contract.md) keeps two display readers on one contract. A console-started session adds a launch record with `owner` (null if started outside this console) and optional `project_id` for a P1b project session. Memory is one level down in `memory/transcript.json`, so deployments can mount that directory into the sandbox (ADR 0009 §5); old `transcript.json` is a symlink the host creates at run start; both readers prefer the canonical path, else the old one.

**Who writes what.** Every file has exactly one writer, in two classes: people-side (trusted input to the agent) and agent-side (untrusted content for a person).

| file | writer | read by | is it evidence? |
|---|---|---|---|
| `memory/transcript.json` (old `transcript.json`, symlink) | model (reads it back each turn) | model | no — the model's own memory |
| `human/inbox.jsonl` | person (console API or `limes say`) | host, read-only mounted into agent | yes — model cannot write it |
| `human/files/<relpath>` (P1a) | person: console human-file attach for a running session | agent shell `/human/files/…` (read-only); console read-only list | yes — no write/overwrite/delete by model; attaches send no message; dirs `0755`/files `0644` (agent-readable, not secret) |
| `human/project.md` (P1b) | person's Project instructions, written by console launcher for a project session | agent shell `/human/project.md` (read-only; K8s only with shared human claim); console read-only | person-authored environment input, not prompt-injected/policy; model reads it only if it chooses; `0755`/`0644` |
| `host.pid` | host (publishes pid) | console and `limes stop` (check, `SIGUSR1`) | yes — signal path, not a writable stop file |
| `meta.json`, `log/` | host | console, `limes show` | display only |
| `log/live-command.txt` (single foreground command only) | host | `limes watch` | no — best-effort display tail, removed at command end |
| `exec.jsonl` | host, chained | `limes watch`, console, `limes-audit` | host's word; model can rewrite it — [limitations](limitations.md) |
| `usage.jsonl` | gateway, chained | `limes-audit`, console quotas | yes, outside sandbox's reach |
| `console.db` → `launches` (optional `project_id`), `console_audit` (append-only, 25 actions); `file_sessions` (`files`/`empty`/`repo`), `sources` (uploads or one Git row `url`/`ref`/`commit`), `projects`, `human_files`, `artifacts` (`from` may be `declared`), ADR 0033 tool tables, ADR 0035 `providers`/`provider_sessions`/`mcp_servers`/`mcp_server_sessions`/`skills`/`secrets` metadata/`toolhost` | `console/db` through `console/repo` (called by `console/launcher`, `console/server`, and the repository-backed audit sink for core); one-time legacy importer; `console/core` production code does not import it | console only — `0600`, host-owned, outside agent-writable `sessions/<id>/`; agent reads it read-only locally, can't see it on K8s shared claim; never a secret value or Git token | yes — what console started/stopped, person label, audit rows (25 actions), file facts, Projects, resolved commits, person registries; never in model context |
| `tools/candidates/<tool_id>/…`, `tools/active/<name>/…` | `console/durable/tools.mbt`: candidates written at proposal (`store_tool_candidate`); `active/` synced from DB active tools + candidates at activation/revoke/startup/reconciler boundaries (wave 6; `0755` dirs/`0644` files, atomic replacement; stale/orphan/hidden removed; candidates never deleted) | console; toolhost reads `tools/active` read-only; agent only if `<home>` is mounted read-only at `/state` (derived files, never authority) | derived tool artifacts; not evidence; outbox rows/API are facts |
| `files/<session>/artifacts/<id>/…` (snapshot blobs; legacy `*.json.imported`) | console launcher (`console/launcher/files.mbt`) | console only — host-owned, outside agent-writable `sessions/<session>/`; agent reads `files/` read-only on local `/state` bind, can't see it on K8s shared claim | snapshot bytes of kept files; never in model context |
| `launches.jsonl`, `console-audit.jsonl`, `files/<session>/{sources,artifacts}.json` | legacy only — imported once into `console.db` on first open, then renamed `.imported` | console importer only; never written by new sessions | inert old inputs after import; not the live store |
| `workspaces/<session>/sources/…` | console launcher (`console/launcher/files.mbt`), before launch | console read-only; agent only via read-only seed at `/work` | materialized upload seed — read-only to agent |
| `workspaces/<session>/` + `.git/` (P1b repo mode) | console launcher (`console/launcher/git.mbt`), before launch | console read-only; agent sees the seed read-only at `/work`; on K8s `/state` mounts the whole claim read-write, so the seed is also writable via `/state/workspaces/<session>` (single-node storage, not per-session isolation); `.git` copied to work copy, excluded from `workspace.diff` | cloned repo at resolved commit — read-only at `/work`; remote branch written only by a person's push |
| `uploads/<upload-id>/…` | console launcher (staged by server upload stream) | console only; TTL-swept | staging only — never a source until session creation |
| `<secrets_dir>/<sec_…>` (local `/config/secrets`) | `console/durable/secrets.mbt` (sole owner from wave 5) on `POST /api/secrets` or an inline provider/MCP credential; read/health via `secrets.mbt` behind core's `SecretReadPort` | console only (`0600` files, `0700` dir); read by `console/core/{provider,mcp}.mbt` for gateway leases and by `console/server/mcp_discovery.mbt` for a person-triggered `tools/list` probe; never the DB, audit, logs, catalogs, argv or any session; the agent never mounts it | secret values; DB/audit keep only `credential_ref` ids and a fingerprint |
| `<home>/skills/<name>/…`, `.disabled-<name>/` (imported skills) | console `console/launcher/skills.mbt` on `POST /api/skills/import` (rollback-safe multi-skill placement), `PUT /api/skills/{name}` (moves bytes between `<name>` and hidden `.disabled-<name>`), `DELETE` (stages dirs, deletes row, restores on DB failure) | console; local/socket sessions get enabled dirs read-only at `/skills` (host scan skips dot dirs); host indexes it per run | host-owned skill bytes from Git; no model write path, never prompt-injected |
| `mcp/catalog.json`, `mcp/catalogs/<session>.json` | `console/durable/mcp_catalog.mbt` via core's `McpCatalogSink` (content derived by core from DB `mcp_servers` + active DB tools + `limes_control`) | agent (`LIMES_MCP_CATALOG`), console; gateway lease/policy authoritative | derived discovery data; never secrets or server URLs beyond the catalog's communication fields |

**One resolution for the human side.** A launched session mounts its human directory read-only at `/human` (`inbox.jsonl`, P1a `files/`, P1b `project.md`; the console writes `human/files/<relpath>` and `human/project.md` there); a hand-started session keeps it under its own directory. Rust CLI: `limes_session::human_inbox_for`; MoonBit console: matching rule in `console/session` (`LIMES_HUMAN_DIR` override, else launched shape, else session default) ([ADR 0006](adr/0006-console-control-plane.md)). Launchers (`none`, `socket`, `k8s`; legacy `local`/`kiri`/`docker`/`podman` for compatibility) are in [console/README.md](../console/README.md) and [local-first](local-first.md). The console is the MoonBit module `console/` on MoonBack 0.9.0 ([ADR 0010](adr/0010-moonbit-console.md)): `console/server` is its only MoonBack contact, it owns the LLM-provider control plane and credential source, and a session gateway holds only a lease's in-memory copy.

### The optional edge

`edge/` is an optional MoonBit ASGI process outside the four boundaries above: OpenAI/Anthropic wire endpoints, ACP, A2A and an Agent Skills index, mapping each external request to one limes session through the console's normal `/api/sessions` path. It holds only the single-person console bearer token — no provider/MCP key or loop policy — is outside the gateway's TCB, and is not deployed by default. See [edge/README.md](../edge/README.md).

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

Five imports, not seven: the `0.2.0` regrouping of the former seven by what they bound. `work` is the model's hand on the machine and background work (`executor` + `tasks`); `state` is what the host sets and reports (`config` + `meter`); `control`, `memory`, `llm` are unchanged. Every method kept its name except two state accessors (`config.current` -> `state.settings`, `meter.current` -> `state.usage`) and their records (`settings-snapshot`/`usage-snapshot`), mapping in the 2026-12-14 update of [ADR 0002](adr/0002-rust-host.md).

`0.3.0` is the current breaking bump: `execute-until` gained a pattern list and hang window, and `work` gained `execute-stream` with `exec-event`; the five imports, other interfaces and `exec-result` shape are unchanged. A component built for `0.2.0` is refused and must be rebuilt; so must one for `0.1.0`. [ADR 0027](adr/0027-streaming-observations-implemented.md) records the streaming change.

Every one of those signatures is a deliberate choice, not a convenience:

- **`work.execute(shell, timeout_s)` — not `(cmd, args)`.** Freehand's primitive is a shell line, and *time* is the model's lever: a fixed cutoff turns one long wait into hundreds of polls (Freehand measured 334 polling calls at 10× the cost of an agent that set its own timeout); argument lists would take that lever away. Each call is a fresh `bash -lc` in the session workdir with stdin `/dev/null`; `cd`/exports do not persist, and a deadline keeps the output printed before it plus `[killed after Ns timeout]` (exit 124), the same marker `execute-until` and OpenSandbox use. `$LIMES_WORKDIR` is set to the command's actual absolute workdir on the local runtime. There is no per-command workdir/env: the model uses `cd`/inline env or a task's `workdir`.
- **`execute-many` exists, and the model asks for it in its reply.** Independent commands run concurrently because the model batches them, not because a harness heuristic guessed; a reply may carry `{"action":"exec","commands":[...]}`, results in input order. Measured: two 1 s commands in one batch take ~1.15 s.
- **`execute-until` stops on an output pattern, or on silence.** The model names the text it waits for — `error:`, `tests passed`, a URL — as a string or list; the host watches output and kills the process group the moment the first matching pattern (in list order) appears, and a `hang_s` window does the same when output stops. A build failing in the first two seconds ends then instead of at deadline (measured: a 10 s loop stopped at 0.6 s). Patterns are literal substrings, at most 16, each at most 256 characters.
- **`execute-stream` lets the guest react mid-command, and nothing more.** With `stream: true`, the host returns `result<stream<exec-event>, string>`: `chunk` events are raw output as it arrives; one terminal `finished`/`failed` event carries the result. The guest loop reads chunks and can drop the stream on a matched pattern, killing the process group; the host records the same `exec` row and journal facts. The model still sees only the result at the end of the turn, so the stream is guest/harness policy, not live model observation ([ADR 0027](adr/0027-streaming-observations-implemented.md)). While one foreground command runs (plain `execute` included; batches do not share a tail), the host keeps a best-effort `<session>/log/live-command.txt` for `limes watch`.
- **`work.spawn` gives the model a handle, not a scheduler.** Background work is started, polled, waited on and cancelled by the model. The host owns the process: `cancel` and a task's deadline kill its whole process group, and a session never ends with a live task behind it. A command's output goes to `log/tasks/<id>.out`, not the reply, so polling does not grow the transcript; the model reads it with `$LIMES_SESSION_DIR/log/tasks/<id>.out` (spawn/wait/all show that readable form). Both `kind:"shell"` and `kind:"agent"` accept `workdir`: on the local runtime it must stay inside the task working directory (relative, or absolute within it; created if missing; `..` and symlinks refused; agent tasks resolve it synchronously before the task is recorded), and local shell tasks run there; a remote shell task takes an absolute sandbox path (relative is refused) passed to the provider as `cwd` (OpenSandbox; no host-side creation/containment, provider-defined behavior). A plain `exec` with `"background":true` is shorthand for a shell task; `stop_on`/`hang_s`/`stream` with it are rejected (`bad-background`) rather than silently dropped, because a task has no output watcher. A task that hits its `timeout_s` ends `Cancelled` (like `cancel`); partial output stays in its log and, on the local runtime, the log ends with `[killed after Ns timeout]` (a remote provider reports its own state/URL).
- **One lifecycle, two kinds.** `kind: "shell"` is a command (spends CPU); `kind: "agent"` is another instance of this agent with its own context and session directory (spends tokens every turn). They share spawn/poll/wait/cancel/all because the lifecycle is identical — two copies would duplicate every cap, cleanup path and bug. `kind` tells the model which cost it is buying.
- **Agent tasks are opt-in per run (`limes run --allow-subagents`), and off otherwise.** With the flag off the prompt omits sub-agents (374 words instead of 490), the guest refuses an `agent` spawn locally *before* calling the host, and the host refuses it again if anything bypasses that — the refusal says only "not available in this session", never the switch's name. `LIMES_SUBAGENTS` is deliberately **ignored** (an inherited environment must not start a second loop); enabling it is a CLI argument, and `limes doctor` says so when set. Measured: four sub-agents plus the parent ran on **10 threads** before M0; M0 gives each agent job its own worker thread, bounded by `LIMES_MAX_SUBAGENTS`. `spawn` takes an optional `workdir`: sub-agents share the parent's directory by default, and concurrent read-modify-write loses updates silently (measured: 200-increment counter ended at 101; two `git commit`s collided on `.git/index.lock`).
- **`memory.read` / `memory.write` — not `append` / `truncate`.** The whole transcript moves as one value, so the interface suggests nothing about when or what to forget. The model also reaches the same file directly: every command runs with `LIMES_TRANSCRIPT` pointing at it, and the transcript is re-read from disk at the top of every turn, so an edit made with `jq`/`sed` is what the model sees next — the harness never overwrites it. Size is never a reason for the loop to delete messages: on a provider `context-overflow` it sends a bounded request view and leaves the transcript untouched with a factual note.
- **`state.usage()` reports numbers, never advice — and the model can read them.** Every observation ends with one line: turn, message count, context size against the model's own limit, cumulative tokens, cumulative cost, elapsed time. The host never says "you should compact now"; it says what was spent.

There is **no compaction of memory**. An earlier version trimmed to the last 12/24 messages at 75%/90% of the window — exactly the preset Freehand's ablation measured as +19% cost at unchanged accuracy — and a later one-shot fallback rewrote the transcript when the provider answered "context too long". Both are gone. The only size fallback left is a bounded **request** view on provider `context-overflow`: the next call sends the system message + the most recent messages and a factual note, while the transcript file stays exactly as the model left it; the model edits its transcript if it wants future calls smaller. If the bounded request overflows again, the run fails with the typed error rather than deleting memory or trying a third request. Full model/environment split: [Freehand check (agent loop)](#freehand-check-agent-loop).

### Agent shell contract

**Contract (prompt and host).** The prompt states the capabilities and bounds, not a workflow:
each `exec` is a fresh `bash -lc` in the task workdir (`$PWD`, and `$LIMES_WORKDIR` on the local
runtime), so `cd`/environment exports do not persist; stdin is `/dev/null`; `timeout_s` defaults
to 120 and is clamped to 1–86400; combined output is capped at 1 MiB with a
`[output truncated at N bytes]` marker and ends with `[exit N]`. A shell or agent task's
`workdir` must stay inside the task workdir (relative, or absolute within it; created if
missing; `..` and symlinks refused); a shell task's log path is shown as
`$LIMES_SESSION_DIR/log/tasks/<id>.out`. `background:true` on `exec` is a plain shell task;
`stop_on`/`hang_s`/`stream` apply only to a single foreground exec. Unsupported fields are
rejected with typed reasons instead of silently dropped: `exec`/batch `workdir`/`env`
(`bad-workdir`/`bad-env`), batch/task/done watch fields (`bad-batch-watch`/`bad-task-watch`/
`bad-watch`), top-level batch `background` (`bad-batch-background`; per-command background is
still accepted), mixed background/foreground batches (`bad-batch-mix`), task `background`
(`bad-background`), task `env` (`bad-env`), non-spawn task `workdir` (`bad-workdir`, it belongs
on a spawn), non-boolean `background` and non-string `workdir`; watch fields on
batch/task/background/done are refused by presence (including `null`/`false`/empty), while
`background:null` and `workdir:null` count as absent.

Host fixes: plain/batch exec closes stdin (`run_shell` previously inherited the host's stdin);
a plain/batch command that hits its deadline keeps the output printed before it plus
`[killed after Ns timeout]` and exit 124, matching `execute-until` and OpenSandbox (previously
only the marker was returned); markers are appended without doubling a trailing newline or
adding a leading one on empty output. `work.spawn` for `kind:"shell"` honors `workdir`
(local: resolved against the session workdir inside it and created; remote: a trimmed absolute
POSIX sandbox path starting `/` — relative and Windows-style paths are refused — passed as
`SpawnSpec.workdir` → OpenSandbox `cwd`; previously ignored for shell tasks). `command_env`
sets `LIMES_WORKDIR` to the command's actual absolute workdir (plain exec, tasks, agent
children), so it matches `$PWD` on the local runtime. Task `workdir` resolution is constrained
inside the session workdir and rejects `..`, root/prefix and symlink components for **both**
shell and agent tasks (the earlier unrestricted shell-task `workdir` let a model bind the
session root or an arbitrary host directory read-write under `bwrap`); `BwrapPlan::build` also
refuses a workdir equal to/inside the session directory or a symlinked workdir. A nested CLI
`LIMES_HOME` inside the workdir is hidden with a fresh tmpfs after the workdir bind, with
`memory/`, `log/tasks/`, `skills/` and catalogs bound back inside; when `LIMES_HOME` *is* the
workdir (the workdir itself cannot be hidden), every existing private home tree
(`sessions/`, `human/`, `audit/`, `files/`, `uploads/`, `workspaces/`, `ephemeral/`, `mcp/`,
`tools/`) is hidden with a fresh tmpfs and existing `console.db`, `console.db-wal`,
`console.db-shm` and `host-bridge.json` are replaced with a read-only `/dev/null` bind, while
the model's own files in the workdir stay visible. Because the names are indistinguishable
when home *is* the workdir, a model file named like one of those private trees/files is
treated as host state and hidden; keeping `LIMES_WORKDIR` separate from `LIMES_HOME` gives a
clean model tree. A home outside the workdir or a workdir inside the home needs no hiding. `task all` names a finished shell
task's log path once; a **local** background shell task that hits its own `timeout_s` still
ends `Cancelled` (the lifecycle is pinned; WIT has no timeout state), but the timeout is a
durable host fact: the log ends with `[killed after Ns timeout]`, the task ledger
(`log/tasks/index.jsonl`) end event and session journal `task.finished` carry
`"timed_out": true` when the task's own deadline fired (absent for an explicit cancel/person
stop; replayed from the ledger on resume), and `Tasks::timed_out(id)` exposes it. Terminal
journal facts are written by whichever call observes the terminal state first — `poll`,
`wait`, `cancel` or `all` — so a model that only lists tasks (`task all`) still leaves the
journal with the outcome. A remote
provider's timeout state/log URL is provider-side (OpenSandbox maps exit 124 to Done and no
host marker or `timed_out` is recorded). `journal` `task.requested`
carries the requested `workdir` (null or string); the resolved directory is recorded in a local
shell task's `exec_log` and in an agent task's child command facts when it runs commands, while
a remote shell task's provider `cwd` is not recorded and `task.started` has no workdir.

**Freehand check (agent shell contract).**

- **What stays with the model:** the task; every shell line; whether to run one command, a
  batch, a watched foreground command (`stop_on`/`hang_s`/`stream`) or background tasks;
  `timeout_s` within 1–86400; `workdir` within the local task workdir (or an absolute remote
  shell path); `cd`/inline environment changes; which task log to read and when to wait,
  cancel, retry or stop; what to edit in its memory. The prompt states capabilities, defaults,
  bounds, paths and wire shapes; it does not script strategy (no "send two replies", "combine
  them", "rather than polling", or "set timeout to what it deserves"). The host never parses
  model text; the guest validates the wire shape, and every refusal is a typed fact.
- **What the environment enforces:** one fresh `bash -lc` per command in the task workdir
  (`$PWD`; local `$LIMES_WORKDIR`); stdin `/dev/null`; the 1 MiB output bound with its marker
  and `[exit N]`; the deadline (default 120, clamp 1–86400, process-group kill, partial output
  + marker + exit 124); task caps, lifecycle and log files; local task `workdir` containment
  (no `..`, absolute outside, root/prefix or symlink components); bwrap's mount view, including
  the tmpfs over a nested `LIMES_HOME`; the remote provider boundary (absolute POSIX
  `workdir`; no local containment/creation); and typed rejection of fields the wire does not
  support. These are bounds and validation facts, not task policy.
- **Fact vs policy:** outputs, exit codes, timeout/stop markers, task handles and log paths,
  `$LIMES_WORKDIR`/`$LIMES_SESSION_DIR`/`$LIMES_TRANSCRIPT`, and typed `bad-*` reasons are facts
  the model can act on. `timeout_s` 120 is a default when the model did not choose, not a fixed
  cutoff; 1 MiB and 1–86400 are bounds with visible markers; rejecting unsupported fields is
  validation, not a hidden plan or a retry decision. A task timeout is recorded as a host fact
  in the ledger/journal (`timed_out: true`) while its wire state stays `Cancelled`, and the
  model still sees its log marker; the host records the fact and makes no retry/cancel/stop
  decision. Nothing auto-retries, auto-resumes, compacts, approves a command, or captures a
  successful command as a tool.
- **What the model can see:** the command's combined output with exit/status markers; its own
  workdir files (bwrap hides host home state — session records, `human/`, audit, `files/`,
  `uploads/`, `workspaces/`, `ephemeral/`, MCP catalogs/tools, `console.db*` — even when
  `LIMES_HOME` *is* the workdir); task
  handles, poll/wait/all lines and the log path its own shell can read; its environment
  variables; typed rejection reasons. It does not see host `exec.jsonl`, the journal/ledger
  (`timed_out` is a host/person fact), bwrap
  mount details, audit rows or another principal's state; a remote provider's log URL, env,
  timeout state and cwd are provider-side and documented as not host facts.
- **Deliberately not added:** per-command `workdir`/`env` on `work.execute`/batch (the WIT
  stays minimal; the model can `cd`, assign inline or ask for a task `workdir`); watchers on
  batches/tasks (typed rejection instead of a silent drop or an adapter-level watcher);
  interactive stdin/PTY; remote workdir creation; automatic retries, fixed command policy,
  hidden prompt strategy, or auto-capture of successful commands.

**Tests.** `host_tests.sh` +31 host-test assertions (stdin EOF on plain/batch, timeout partial
output + marker on plain/batch without a blank line, shell-task workdir + `$LIMES_WORKDIR`
parity, escaping workdirs rejected for shell and agent tasks with no side effects, unsupported
exec/batch/task fields including mixed batches and non-spawn workdir rejected with no command
run and no task/agent session started, timed-out task log partial output + marker without a
blank line, timeout `timed_out: true` in journal and task ledger (observed through `task all`
alone in the deadline test), cancel log no marker and no `timed_out`, `journal` requested
workdir, `task all` paths for finished
shell/running/cancelled/agent tasks, readable log path, all-background batch tasks, background
+stop rejection), `local_sandbox_tests.sh` +15 bwrap assertions (task workdir/session-root/escape,
nested `LIMES_HOME` hidden/home-state/transcript/workdir, and `LIMES_HOME == workdir` private
trees/`console.db` hidden while the model's own file stays writable), one Rust unit test
(`plain_exec_deadline_timeout_keeps_partial_output`), bwrap unit tests, one kernel prompt test
(including no workflow-advice checks), and protocol test updates; MoonBit total **850** (wasm
**117**, js **111**, native **622**), Rust **266**, shell **1979**; production files 94,
layer/security gates unchanged; no new route/API/WIT/package/schema. The LLM suite
(`tests/llm_tests.sh`, 23 test cases) covers memory-preserving overflow, the bounded recovery
request, the second-overflow typed error (memory kept, 7 requests, no third attempt),
truncation/retry and the Anthropic shape; protocol tests cover the corrected `unknown-action`
message (`exec, task or done`; `job`/`subagent` remain accepted legacy aliases). The agent-loop
closure history is in [development](development.md) and [roadmap](roadmap.md); the shell
contract's Freehand boundaries are the block above.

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

The loop is one implementation (`kernel/loop/`); a **harness** is a thin entry package giving it a policy and its own component. Six exist: `minimal` (no extra policy, the default), `plan` (a short numbered plan first, re-stated every third turn), and the profile loops `code`, `verify`, `research`, `code-moonbit`. `limes:dev` carries all six; a deployment opts in with `LIMES_HARNESSES`, and the toolchain for `code`/`verify`/`code-moonbit` remains a deployment concern.

Which harness runs a task or a subtask is the **model's** decision, made when it delegates:

- the person loads a named set: `LIMES_HARNESSES="plan=build/components/limes-harness-plan.component.wasm"`;
- `work.spawn(kind = agent)` carries `harness` and **must** name one — a missing/unknown name is a refused turn listing the set, and a `shell` task may not name one;
- `state.settings().harnesses` gives the model the names and one-line hints, rendered by the shared prompt as a capability notice;
- the host loads each component with the **same linker**, so a harness has the same five imports and no WASI; tree budget, credential boundary and ledger are runtime properties no loop choice can change;
- `log/tasks/index.jsonl` records which harness ran which subtask, and every `meta.json` (root and sub-agent) carries `harness` plus `component_sha256` — loop name and digest of the bytes that ran it. Recorded is not pinned: only `LIMES_AGENT_SHA256` pins the run's own component.

The root session's harness is the component the run started with (`minimal`). Each level chooses for the next; the rule is recursive and every edge is recorded. [ADR 0008](adr/0008-harness-selection.md) records what this deliberately does not do: no hot swap, no plugin market, no per-harness digest pin yet, no fuel.

**Whole-task delegation, at the prompt boundary (experimental).** With sub-agents on and more than one loop offered, the `minimal` prompt tells the model it may spawn an agent task naming another offered loop with the *entire* task as its spec, wait, and return the child's summary — a capability notice, not a new component, import or route. The run's own loop is listed first (a one-loop run prints no notice); delegating to it is self-recursion. The root keeps its launch component (`meta.json` still `minimal`); the child's record carries the chosen harness and digest; delegation starts a fresh instance, never a hot swap.

The four profile loops are components over the same shared loop and five imports (`work`, `control`, `memory`, `llm`, `state`) with no WASI, so no profile can add a capability:
- `code` (CodeAct): represent actions as code — write a script, run it, inspect the result.
- `verify`: draft, check it with real commands and tests, revise, and claim done only when the evidence is in the workspace.
- `research`: scope the question, gather evidence, read the sources, outline, synthesise, and cite the paths and URLs used.
- `code-moonbit`: CodeAct for this repository's MoonBit; edit `.mbt`, run `moon check`/`moon test`/`moon build`, inspect, iterate. It needs a MoonBit toolchain in the image; `limes:code-moonbit` is also the **builder image for the tool loop** (`limes-forge` + `limes-toolhost` + MoonBit toolchain, [ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)).

`code` and `verify` need a toolchain-carrying image and writable workspace; `code-moonbit` checks for `moon` and, if missing, installs the official toolchain into the session's writable area at runtime (fails cleanly offline). `limes:dev` ships components, not toolchains. `research` has no typed embedding/retrieval import: discovery is ordinary commands and MCP. The selector for a declining model and consensus are not implemented. None of the four profiles has passed the bench gate in [roadmap](roadmap.md); [limitations](limitations.md) has the gaps.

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
                           hang_s 1..86400, boolean stream; background + stop_on/
                           hang_s/stream is rejected (bad-background)
              exec, one command  → work.execute(shell, timeout_s)            (async)
              exec, a batch      → work.execute-many(commands)               (async)
              exec, stop_on/hang → work.execute-until(shell, timeout, patterns, hang_s)
                                     host watches output; first match or silence kills the group
              exec, stream:true  → work.execute-stream(shell, timeout, hang_s)   (async)
                                     guest loop reads chunks; a match or finish drops the
                                     stream, and the host kills the group
              exec, background   → work.spawn("shell", shell, timeout)       (async)
                                     handle returned; output to log/tasks/<id>.out,
                                     shown as $LIMES_SESSION_DIR/log/tasks/<id>.out
              exec, background + stop_on/hang_s/stream → retry bad-background
              a sub-agent        → work.spawn("agent", task, timeout[, workdir]) (async)
              task poll/wait/cancel/all → work.*                             (async)
                 host: bash -lc in its own process group and user+PID namespace;
                       the deadline kills the group
                       (SIGTERM, 250 ms grace, SIGKILL), results in input order
              retry → the typed reason goes back as a `[harness]` message
              context-overflow → retry once with system + recent messages only;
                                 transcript unchanged + one `[harness]` fact
              re-read the transcript from disk   ← the model's own edits win
              append the observation + one status line, e.g.
                [turn 4 | 9 msgs | ctx 18.4k/524.2k | 22.1k in / 640 out | $0.0031 | 4m12s]
              memory.write(transcript)   host: atomic rename
           }
```

The host has no `for turn in …` loop. It calls `run` once; the loop is
`kernel/agent/agent.mbt`.

### Freehand check (agent loop)

- **What stays with the model:** the task; every reply/action; whether to exec, batch, watch,
  spawn, delegate (and which offered harness), wait/poll/cancel, or finish; the timeout; when
  to read or rewrite its transcript and what memory to keep. The loop does not plan, choose a
  tool, decide the task is done, compact memory, or retry a task after a refusal.
- **What the harness profile is:** operator-loaded policy, not hidden host policy. The root
  loop is the component the run started with; each harness adds only a prompt suffix and an
  optional "say where you are" cadence line (the `plan` profile). It adds no import, capability,
  budget rule or protocol change; the model chooses which offered harness runs a delegated
  agent task, and name + component digest are recorded (not pinned, except the root digest).
- **What the environment enforces:** the five typed imports and no WASI; the turn, spend,
  task/sub-agent and output caps; protocol validation before execution; typed error prefixes
  (`rate-limit`, `auth`, `model-not-found`, `context-overflow`, `bad-request`, `upstream`,
  `network`, `protocol`, `truncated`, `tool-call`) returned as facts; `state.usage()` numbers.
  Transport retries for 429/5xx/connect errors are bounded runtime reliability, not a task
  retry. A `context-overflow` gets one bounded request view; the transcript is never trimmed.
- **Memory ownership:** `memory.read`/`write` move the whole transcript and the loop re-reads
  the file before and after every model call, so the model's edits win. There is no threshold
  compaction and no overflow rewrite: the transcript stays as the model left it; the model gets
  the status line and the `[harness]` note and edits its own memory. If the bounded request
  overflows too, the run fails with the typed error.
- **What the model sees:** its transcript/messages, command observations and status footer,
  typed errors and `[harness]` notes, human lines, skills/tools/MCP notices, and the offered
  harness hints. It does not see host journals/ledgers, gateway config, other sessions or the
  host's own logs; those are host/person facts.
- **Deliberately not added:** a planner or automatic compactor, automatic task retry/resume,
  approval, hidden prompt strategy, automatic capture of a successful command as a tool, a hot
  loop swap, a harness that changes schema/capabilities, or host rewriting of model source.
  The control plane's durable/outbox Freehand rules are separate
  ([ADR 0037 §Freehand check](adr/0037-durable-and-sqlite-layers.md#freehand-check)); the shell
  contract's is [above](#agent-shell-contract).

### Why the ABI is async, and what it costs

The async ABI's headline purchase is that **many component instances can be parked at once on one bounded thread pool**; the other is `execute-stream`, which lets the guest read chunks while a command runs. A synchronous call would otherwise behave the same, because the guest has nothing else to do while it waits.

Sub-agents make the first matter: each is another instance with its own store, and a thread per sub-agent would cap parallelism at the thread count. On the async ABI they are fibers — measured in `crates/host/tests/concurrency.rs`, six sessions parked on a command finish in ~1.4 s with the thread count unchanged.

The CLI does *not* use it for concurrent root sessions: `limes run` is one root session per process by design — how many independent tasks run at once belongs to the person (more containers), not the runtime. Sub-agents use it: before M0 children were fibers on one driver thread; M0 gives each agent job its own worker thread, so a sub-agent costs a store, a fiber and one thread (bounded by `LIMES_MAX_SUBAGENTS`); a streaming command parks a fiber on the read loop. For a root session that never delegates or streams, the async ABI is a cost paid ahead of those capabilities:

| | sync ABI | async ABI (now) |
|---|---|---|
| threads for one session | 1 | 9 measured (main + tokio workers = cores) |
| component | 96 KB | ~253 KB (184 KB at async adoption; +41.5 KB was the async runtime alone) |
| static host | 11.2 MB | ~13 MB |
| wasmtime feature | `component-model` | `component-model-async` — Tier 1 on wasmtime 51 (fuzzed; a default cargo feature since 48; it was labelled *"very incomplete"* before 50, and that caveat now covers only off-by-default extensions) |

That trade is deliberate and recorded in [ADR 0002](adr/0002-rust-host.md): keep the
substrate for model-spawned sub-agents, and keep a test that fails if the pooling property
ever regresses.

## MCP tool capability after the proxy

The MCP integration is the CLI path (`limes-mcp` through the per-session gateway, [ADR 0013](adr/0013-mcp-gateway.md)). **The five imports stay final; no typed `tools` import:** [ADR 0014](adr/0014-tools-capability.md)'s typed capability was rejected as not a clean design when the tool loop closed ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)). With `shell: false` the host permits only a `limes-mcp` invocation and rejects metacharacters, arbitrary binaries and background work, so the model reaches tools without a general shell or a sixth capability. Cost: one shell + CLI round trip per call; the gateway must be reachable from the command.

MCP **Discover tools** (`POST /api/mcp-servers/{name}/discover`) is a person action on the console: it reads the saved server's URL/auth/credential and runs a bounded `initialize` → `notifications/initialized` → `tools/list` (JSON/SSE, `nextCursor` pages) to save the live tool list; adding/editing a server still makes no probe, and there is no automatic/background discovery, OAuth or persistent SSE client. Tool artifacts, the builder (`limes-forge`), the minimal runner (`limes-toolhost`) and the default tool-first capability profile are in [ADR 0017](adr/0017-tool-artifacts-and-toolhost.md); the closed loop is in [ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md). The console stores MCP server entries (and optional artifact metadata) in `console.db`, serves the artifact view read-only, secret-free at `GET /api/tools`, writes the catalogs and derived active dirs at explicit boundaries and via the person-triggered outbox reconciler (four MCP/toolhost mutations enqueue a `refresh_mcp_catalogs` row in the same transaction; `activate_tool`/`revoke_tool` also enqueue `sync_tool_active`; the derived `tools/active/` is synced at activation/revoke/startup/reconcile; `GET,HEAD /api/outbox`, `POST /api/outbox/reconcile`; startup syncs active dirs before the lazy toolhost rule, materializes catalogs and may resolve open rows for either action, then reports any remaining; no background/automatic reconciler), and never executes a tool; locally its socket launcher runs the DB-free `limes-toolhost` container from the dedicated image and leases MCP credentials from the secret store ([docs/mcp.md](mcp.md)). `limes:code-moonbit` (builder) and `ghcr.io/xudaotutou/limes-toolhost` (runner, no compiler/key; local `limes-toolhost:dev`) are separate images ([deploying](deploy.md#tools-and-the-toolhost-image)).

**Model-proposed tool sedimentation (Phase 1, ADR 0033).** The primitive is an MCP tool on the console, not a typed import: `limes_control` (synthesized when proposals are on and the console knows its own URL) exposes `tool.propose`; the gateway routes it `limes-mcp → gateway → console` and adds `x-limes-session-id` only for that lease (`session_header: true`), never for external/person-configured/DB-toolhost servers. The console validates manifest/Wasm from the session work copy and writes candidates under `<home>/tools/candidates/`; `console.db` (schema v7; v6 detail/registry tables unchanged) records `tools`, `tool_builds`, `capability_grants`, append-only `control_events` (plus the ADR 0035 registry tables and the schema-v7 outbox). Empty-permission pure-compute tools auto-activate (session scope default; `LIMES_TOOL_AUTO_GLOBAL=1` allows shared); tools requesting `fs`/`net`/`env`/`process` stay pending until the person grants them via the **Proposals** view or `/api/tool-proposals` (grant/reject/revoke only; facts shown). Locally the console's socket launcher starts the managed `limes-toolhost` container with `serve --tools-dir /tools` (`<home>/tools/active` read-only, `<home>/tools/state` rw at `/state`); the console materializes/removes active dirs and rewrites catalogs; the toolhost serves `/mcp/<name>`, hot-reloads, never reads the DB. While it runs, active DB tools appear in catalogs as `limes_tool_<name>`; an external `LIMES_TOOLHOST_URL` overrides (mode `external`), and an unavailable toolhost leaves them `served:false`. K8s keeps its pre-v0.21 toolhost shape. Per-session catalogs: `<home>/mcp/catalogs/<session>.json`; `limes_control`/`limes_tool_*` are reserved for person-created MCP servers. Validation/API shapes: [mcp.md](mcp.md#model-proposed-tools-adr-0033-phase-1).

**Freehand check (ADR 0033).** The model decides whether an implementation is worth keeping, what to propose, which tools to call, whether to retry after rejection and whether to use the tool plane at all. The environment supplies facts and bounds — validation results, quota/capability denials, pending/granted/`served` states — not hidden prompt policy. The person holds capability authority (grant/deny/revoke, auto-global policy); the person's action is never a judgment that the abstraction is good. No automatic capture of successful commands, capability-gap counter, `reusable` flag on ordinary calls, host-side auto-proposal, per-command/per-file approval, or host rewriting of model source/artifact. Phase 1 excludes auto-deopt, shell fallback/executor routing, workspace tools, partial capability narrowing/effective manifests, `value_ref`/secret broker, multi-node, OCI signing/marketplace, automatic tool use/recommendation/prompt injection and usage claims. See [mcp.md](mcp.md#model-proposed-tools-adr-0033-phase-1) and [ADR 0033](adr/0033-model-proposed-tool-sedimentation.md#freehand-check).

## What the toolchain actually allows

Each was measured, not assumed (wasmtime 48.0.11, MoonBit 0.1.20261126, wit-bindgen 0.64.0, wasm-tools 1.264.0); answers were re-checked on wasmtime 51.0.2 (2026-12-20) with no WIT or guest-ABI change ([ADR 0009](adr/0009-execution-sandbox-split.md)). Current pins: wasmtime 51.0.2, wit-bindgen 0.64.1, wasm-tools 1.264.0. Full reasoning: [ADR 0001](adr/0001-kernel-boundary.md), [ADR 0002](adr/0002-rust-host.md).

| Question | Answer |
|---|---|
| Can MoonBit emit a component? | **Yes**: `wit-bindgen moonbit` + `wasm-tools component embed/new`; `wasmtime run --invoke 'add(10,20)'` → `30`. |
| Can stock `wasmtime` serve custom imports? | No: only WASI; a custom import needs an embedded host — why `limes` exists. |
| Can the guest spawn a process or open a socket? | No: WASI has no `spawn`; preview1 under wasmtime has no usable `sock_open`. |
| `wasi:http` from the guest? | Reachable in principle, but the outgoing handler is an `async` WIT function. |
| `async func` from MoonBit? | **Yes; this runtime uses it.** All twelve imported/exported functions that can wait are `async func`: the nine `work` methods (`execute`, `execute-until`, `execute-stream`, `execute-many`, `spawn`, `poll`, `wait`, `cancel`, `all`), `control.recv`, `llm.complete` and the `run` export (`prompt`/`version` are declared async too but return immediately). The host serves concurrent host functions. Since wasmtime 48 `component-model-async` is a default cargo feature (enabled here via `Config::wasm_component_model_async(true)`); wasmtime 51.0.2 lists it as **Tier 1** (fuzzed). The *"very incomplete"* caveat covers only off-by-default extensions (`error-context`, more async options, async-stackful, threading, memory64, fixed-length lists). See [async-architecture.md](async-architecture.md#abi-notes-measured). |
| `stream` / `future` from MoonBit? | **Yes; Limes uses streams.** wit-bindgen 0.64.x generates `@async-core.Stream[T]`/`Future[T]`; wasmtime 51.0.2 has `StreamReader`/`StreamProducer` with backpressure/cancellation. WIT 0.3.0 `execute-stream` returns `result<stream<exec-event>, string>`; host feeds a `StreamProducer<HostState>`, guest loop reads chunks and drops the stream to stop the command ([ADR 0027](adr/0027-streaming-observations-implemented.md)). `error-context` stays off by default (MoonBit generator panics on it); streams cannot combine with fixed-length lists; host producer/consumer traits have no `close()` hook; per-store default fiber cap (`max_fibers`, 64) bounds concurrent streams. `future<T>` is unused. |

So `llm`, `work`, `control`'s parked `recv` and the exports are **async**, and `memory` and `state` stay synchronous because they never wait. Measured: two sessions that each sleep 1.5 s finish in 1.66 s together when driven by one process, and two 1 s commands issued in one turn take 1.01 s instead of 2.02 s.
