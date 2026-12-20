# ADR 0009 — The command sandbox is its own container, and production runs it as a K3s Pod

Status: proposed
Date: 2026-12-13
Related: [ADR 0004](0004-execution-boundary.md) — the predecessor this ADR answers, and does
not rewrite; [ADR 0003](0003-isolation-gateway.md); [ADR 0005](0005-security-posture.md);
[ADR 0006](0006-console-control-plane.md); [ADR 0008](0008-harness-selection.md)

## Context

ADR 0004 put the model's commands in the same container as `limes` and listed four triggers
that would reopen that decision. Two of them have fired, and a deployment requirement arrived
with them.

- **Real egress control** (ADR 0004, trigger 2). `unshare -n` is denied inside the container,
  measured; there is no cheaper way to give a command a network of its own while the model
  call keeps working.
- **A microVM-class isolation platform** (trigger 3). A Kubernetes `RuntimeClass` backed by
  gVisor or Kata gives a Pod its own kernel/syscall boundary without this project building or
  operating a hypervisor.
- **Production is Kubernetes.** The target is K3s on real Linux nodes, with a single-host story
  for development only. "One container, one human task" is no longer the whole deployment.

The capability audit added a correctness reason, stronger than hardening taste: the boundary
this project actually ships is the **deployment**, not the import list. The seven typed imports
bound what the loop can do, but `executor` hands the model a general-purpose shell, and what
that shell can see is decided by mounts, network and image — call it `D_exec`. Today `D_exec`
is the agent container, so a command can:

- run `limes` again (the binary and its environment are there), which starts a second session
  outside the tree budget;
- `POST 127.0.0.1:18990/v1/chat/completions` to the gateway, because the gateway shares that
  network namespace by design;
- read sibling session directories and rewrite `meta.json` / `exec.jsonl` in its own;
- write `<session>/stop`, which the host cannot tell from a person's stop;
- write `<session>/human/inbox.jsonl` wherever the deployment did not mount it read-only —
  the caveat ADR 0004's limitations text already records for a careless deployment.

Those are not fixable one by one inside the same container: the filesystem, the network and
the uid are shared, and the fixes for the process (the v0.15 per-command user+PID namespace)
closed visibility into `limes` without touching any of the three. The question is therefore
the deployment's, exactly as ADR 0004 said it would be.

### What ADR 0004 measured, and what this decision keeps

ADR 0004 rejected `podman exec` as a command transport (+96 ms per command, and killing the
client leaves the process alive) and priced the daemon design at +1–3 ms per command. A later
measurement of the same idea put a unix-socket round trip at 66 µs on the development host;
the cost of the split is in the protocol and the container lifecycle, not in the transport.
This ADR adopts ADR 0004's shape **B** — a `Sandbox` trait,
a `sandboxd` that implements `executor` and `tasks`, the loop staying where it is — and changes
two things path B did not settle: the network posture (egress is **open** by default, not
`--network=none`) and the deployment shape (two Pods on K3s, three services on Compose).

The gateway ([ADR 0003](0003-isolation-gateway.md)) is unaffected: it stays on the agent's
loopback and never enters the sandbox. With an independent network namespace, a command
cannot reach it at all — the isolation is structural, not a policy that has to be enforced.

## Decision

**The model's commands run in a container that is not the agent's container.** `sandboxd`
owns the `executor` and `tasks` implementations; the host reaches it over a unix socket
(single host) or the Pod network (K3s). Every supported deployment is described by the
isolation **Tier** it reaches, and `limes doctor` must print that Tier so a deployment cannot
quietly look stronger than it is.

| Tier | shape | key/gateway reachable from a command | agent + session metadata | kernel boundary |
|---|---|---|---|---|
| 0 | one container (today) | yes — same network namespace | yes — same filesystem | shared |
| 1 | Compose / podman / Kiri: separate sandbox container | no — own network namespace | no — filtered mounts | shared (optional host `runsc`, not promised) |
| 2 | K3s: separate sandbox Pod, no RuntimeClass | no — Pod network namespace | no — filtered mounts | shared |
| 3 | K3s: sandbox Pod with `runtimeClassName: gvisor` or `kata` | no | no | **separate syscall/kernel boundary** |

Tier is decided by the platform, not by whether Kubernetes is involved: Compose in Tier 1 has
the same asset isolation as a Tier 2 cluster, and only Tier 3 adds the kernel boundary.

### 1. Sandbox separated from the agent container

- **Agent side:** `limes`, the wasm component, the session directory, and the gateway sidecar.
  Nothing about the loop changes: the component still imports `executor`/`tasks`; only their
  implementation moves behind a trait.
- **Sandbox side:** `sandboxd` (no wasmtime) plus the toolchain. The sandbox image contains
  **no `limes`, no provider key, no session metadata, no human directory, no `stop` file**.
- **Mounts:** workspace (rw), a small shared `memory/` directory (rw, see 5), skills/MCP
  (read-only). The session root — `meta.json`, `exec.jsonl`, `human/`, `stop`, sibling
  sessions — is **not** mounted.
- **Transport:** one `sandboxd` for both deployments; unix socket over a shared volume when
  the two containers share a host, Pod IP + per-task token when they do not. `podman exec` is
  not the transport (ADR 0004's measurement stands).
- **Authority does not move.** `sandboxd` runs commands and enforces deadlines, process
  groups, `stop_on`, cancellation and the output cap. It makes no policy decision, holds no
  credential and writes no audit line: `exec.jsonl` stays the host's record, written from the
  RPC result.
- **The model's view does not change.** One human task is one session tree and one sandbox:
  sub-agents share their task's sandbox and workdir, as they share one today. This ADR does
  **not** adopt per-sub-agent sandboxes (ADR 0004 trigger 1 stays open).

### 2. Production is K3s, Tier 3

One task is a **Pod group**: an agent Pod (agent container + gateway sidecar on `127.0.0.1`)
and a sandbox Pod (sandboxd + toolchain, workspace, optional `memory/` volume). The sandbox
Pod must carry a `RuntimeClass` of `gvisor` or `kata`; that is the acceptance criterion for
production, not an optional hardening step.

- `sandboxd` is reached at the sandbox Pod IP with a per-task token; the token lives in the
  agent Pod's Secret and is never placed in a command's environment.
- `NetworkPolicy` is **not** what keeps the gateway unreachable — it already is, because the
  gateway binds loopback inside the agent Pod. The policy exists for the residual network
  rules in 6.
- Storage: the sandbox owns the workspace (emptyDir or a per-task RWO volume); the agent owns
  the session state. **No RWX is required** unless the optional shared `memory/` volume needs
  it (5).
- **M3a is a go/no-go gate.** The toolchain (bash, git, node, python, a compiler) must run
  under gVisor/Kata on a real K3s Linux node before the launcher work is called done. If it
  cannot, the project stops and decides: different hardware, a different runtime, or an
  explicit Tier 2 with the missing boundary written into the security statement. Calling
  Tier 2 "Tier 3" is out of bounds.

### 3. Single host and development: podman / Kiri / Docker Compose, Tier 1

The same `sandboxd` runs as a separate container beside the agent, on a separate Docker/podman
network, controlled over a unix socket on a small shared volume. This is the development and
single-host form; it is Tier 1 because the kernel is still shared.

- The three supported runtimes are **podman**, **Docker Compose** and **Kiri**. Kiri is a
  Docker Desktop alternative (a Rust container runtime implementing the Docker Engine API, so
  Compose and buildx work against it), not a Kubernetes distribution. It can start a
  single-node k3s for local experiments; that k3s is for development only, is **beta**, and is
  not a Tier 3 validation target (Tier 3 is validated on a real K3s Linux node).
- Compose files are static, so dynamic per-session use stays with the console's local
  launcher; Compose is the packaged/demo single-host form.
- The sandbox container gets its own network, so the gateway is unreachable for the same
  structural reason as in a Pod; the container-security options (`read_only`,
  `cap_drop: ALL`, `no-new-privileges`, pids/memory limits) are the rest of its Tier 1 story.

### 4. Tier 1 is not "Kubernetes-lite", and the document says so

The tier table above is the only ranking this ADR publishes. A deployment must not infer
"sandboxed therefore safe": Tier 1 and Tier 2 protect the credential and the agent's private
data; they do **not** survive a kernel escape, and only Tier 3 claims a boundary at that level.
`limes doctor` must print `sandbox=local|uds|tcp|k8s-pod`, the transport, `runtimeclass`, the
`memory_volume` mode and `tier=0|1|2|3`, plus a warning when a Tier 3 target has no
RuntimeClass. Hiding a downgrade is the failure mode this field exists to prevent.

### 5. `transcript` shell editing is retained, via one small shared `memory/` directory

Editing the transcript with `sed`/`jq` from a command is product behaviour, not a convenience:
the model owns that file and may rewrite it between turns. Giving it up would be a product
regression, so the sandbox and the agent share exactly one small directory:

- The transcript moves to `<session>/memory/transcript.json`; the mount is the **directory**,
  never the file — `memory.write` is tmp+rename, and a single-file bind mount would keep
  pointing at the replaced inode.
- On K3s the volume is RWO `local-path` plus `podAffinity` (both Pods on one node), or RWX
  where the cluster has it. When neither is available, the deployment degrades to
  `memory.read`/`write` only (shell editing off) and `doctor` says `memory_volume=none`.
  The `memory` API path does not depend on the shared volume.
- The alternative — syncing the transcript over RPC at turn boundaries — was rejected: it
  keeps a second source of truth for a file whose whole contract is "the model's edits win",
  and it makes in-turn background edits race the sync instead of the persist.
- Nothing else is shared. Workspace is the sandbox's, `log/` is written by `sandboxd` and read
  through it, and the session root stays invisible to commands.

### 6. Egress is open by default

A command may reach the internet. Closing it is not the point of this ADR: the leaked asset
was the credential, and that was fixed by the gateway in ADR 0003; the residual network risk
is a machine that can `curl`, which is what most real tasks need (package installs, fetching a
page, a networked MCP tool).

- Compose: the sandbox gets an ordinary bridge network, not `internal: true`.
- K3s: the NetworkPolicy blocks private ranges and the cloud metadata endpoint, not the public
  internet. Enforcement is the CNI's; `doctor` reports what it can observe.
- A per-command policy, a proxy allowlist or `--network=none` are **not** built here. ADR 0004
  trigger 2 remains available for a deployment that needs them (see revisit triggers).
- MCP is the exception this decision forces: today a command reaches the gateway's `/mcp/...`
  route because it shares the network namespace. After the split it cannot, so a **broker**
  in the agent container (or its own service) is required for MCP to work at all. That is
  capability work with an ADR of its own when it lands; until then, MCP inside the sandbox is
  a documented regression, not a silent one.

### 7. Sub-agents run per job, not through one serial driver

Historically `MAX_SUBAGENTS` was queue depth: one `limes-agents` driver thread consumed a
queue and awaited each sub-agent before the next, so four sub-agents were four serial runs.
M0 changes this to **per-job**: each agent job gets its own worker thread with its own
current-thread runtime (bounded by the same `MAX_SUBAGENTS`/`MAX_TASKS` caps), because
wasmtime forbids running a component concurrently inside one thread. A separate thread is
also the honest shape for a state that is now remote: waiting on a sandbox RPC must not block
the next job.

The limits stay: the cap, the depth, the shared tree budget, the kill-before-start path and
the replay of `log/tasks/index.jsonl` are unchanged. This is a scheduling change inside the
host, not a new scheduler.

### 8. KubeSolo and Swarm are not supported

- **KubeSolo** (single-node, ~200 MB Kubernetes): its built-in CNI does not enforce
  NetworkPolicy, it has no scheduler, its default runtime has no RuntimeClass, and its usable
  memory leaves little room for a toolchain Pod. It would land at Tier 2–, below Compose in
  the dimensions that matter, at higher operational risk. A deployment that needs a K8s API on
  very small hardware can be evaluated later; it is not a target.
- **Swarm**: multi-host fallback with no Pod, no NetworkPolicy and no RuntimeClass, engineering
  heavier than Compose and no more secure. Multi-host is served by K3s.

Both are recorded here so that their absence from the deployment docs reads as a decision
rather than an oversight. If a real deployment needs either, it reopens with evidence.

### 9. Gateway authentication and a per-session budget ceiling are deferred

ADR 0003 accepted an unauthenticated loopback gateway because "a token a command can read is
not a secret" when host and commands share one uid. The split changes that premise — commands
are in another container — but this ADR still does not build the token:

- The gateway remains reachable only from the agent container. A model command can no longer
  make a call outside the ceiling, so the structural relief exists without new authentication.
- A per-session budget ceiling inside the gateway would be a second accounting path for spend
  that the host already owns (and the gateway's rule is "hold the key, forward, record; decide
  nothing"). Doing it properly means an ADR about where the ceiling lives and how the gateways
  reconcile with the ledger.
- Residual risk, documented rather than fixed: a compromised **agent** container (not a
  command) can still call the gateway directly, and concurrent in-flight calls can overshoot
  the tree ceiling by at most the in-flight count × one call. Webhooks/identity remain out of
  scope. This is re-examined when multi-tenant or metered billing arrives.

### 10. Phases

The work is staged so that each phase is shippable and the risky platform question is settled
early. Estimates are person-weeks for 1–2 people and come from the implementation plan.

| phase | content | exit criterion |
|---|---|---|
| **M0** security baseline | fix the host/loop defects this ADR depends on: human-message burst loss, `done` + human on the last turn, transcript race with background edits, forgeable `stop`, inherited command environment (no nested `limes`, no gateway base URL), output cap with truthful `stopped_early`; ADR + limitations updates | baseline suite green, regression suite for each defect, no claim in the docs that outruns the fix |
| **M1** trait + `sandboxd` | `Sandbox` trait, `LocalSandbox` (behaviour unchanged), `sandboxd` over UDS with exec/until/many, task_*, cancel, ping, process groups, deadline kill, subreaper, output cap; host switch behind `LIMES_SANDBOX`; per-job sub-agents | e2e under `LIMES_SANDBOX=uds`; two 1 s jobs finish in ~1 s; p95 overhead measured, not assumed |
| **M2** Compose (Tier 1) | three services (agent/gateway/sandbox), UDS control volume, shared `memory/` volume, filtered mounts, security options, local launcher, open egress; runtime matrix **podman / Kiri / docker compose** | commands, until/many, tasks, cancel, timeouts, transcript edit and gateway unreachability verified on all three runtimes |
| **M3** K3s (Tier 3) | **M3a** go/no-go gVisor or Kata PoC on a real node; **M3b** TaskGroup launcher (sandbox Pod first, agent Pod with token/Secret, ownerRef, cleanup, RBAC, status/stop aggregation); **M3c** shared `memory/` volume + filtered mounts + NetworkPolicy; **M3d** acceptance matrix | a real K3s node runs a Tier 3 session end to end; `doctor` says `tier=3`; a failed PoC stops the phase and forces a decision |
| **M4** capability completion | MCP broker, per-call `llm` parameters, streaming + cancellation, `select`/event API, harness pin — the capabilities the split breaks or that the audit showed missing | each capability usable inside the sandbox's `D_exec`; WIT v2 documented and gated |

M5 (warm pool, hardening, release) is deliberately not committed here; a warm pool only
matters once short-task latency is measured to be a problem.

### 11. What this does not change

- **The loop and the contract.** No WIT change is required by the split: the host keeps
  serving `executor`/`tasks`; only their implementation moves. Capability work (M4) has its
  own ADRs.
- **ADR 0004's record.** It stays as written. This ADR answers its triggers 2 and 3 and leaves
  trigger 1 (per-sub-agent sandbox) and trigger 4's incident criterion where they were.
- **The credential boundary.** The gateway still holds the only long-lived secret, still runs
  no command, still makes no decision ([ADR 0003](0003-isolation-gateway.md)).
- **The host's non-role.** `sandboxd` is a capability server with the same non-role: it does
  not approve, filter or schedule. A per-command policy in the sandbox daemon would be the
  decider ADR 0004 rejected, wearing a new container.

## Consequences

- **Four holes close structurally, not by patching.** Nested `limes`, the direct gateway call,
  sibling-session reads and forged `stop`/`inbox` writes all depend on a command sharing the
  agent's filesystem, network or uid. Once M1/M2 land they are gone from the model's reach,
  and the docs' caveats about them can be rewritten as history.
- **The `exec.jsonl` caveat narrows.** The record stays the host's word about what it ran, not
  proof of what a command did — but the sandbox no longer mounts the session directory, so a
  model can no longer edit the record. That sentence in the limitations page changes with M1.
- **One invariant is amended.** "One human task, one container" becomes "one human task, one
  session tree, one sandbox, described by its Tier"; the deployment decides whether that is
  two containers in a Pod or two Pods. AGENTS.md, the architecture page and the deployment
  docs have to say the same thing — a stale invariant is how the next agent builds the wrong
  shape.
- **The cost is real and paid up front.** A second image (toolchain, larger and slower to
  pull), a second lifecycle for the launcher, an RPC per command (+1–3 ms per ADR 0004's
  estimate; the socket round trip itself was measured at 66 µs), an extra Pod to start before
  the agent on K3s, and a shared `memory/` directory whose storage semantics have to be
  satisfied by `podAffinity`/RWO or RWX. `podman exec` was measured and rejected; nothing here
  reopens that.
- **Tier 0 remains, labelled.** `LIMES_SANDBOX=local` keeps the old in-container behaviour for
  environments that cannot run a second container and for diagnosis. It is a fallback with a
  printed Tier, not the shipping path.
- **A downgrade is a decision, not a default.** If M3a fails, the project does not quietly ship
  Tier 2 as production; it records the failure and takes a new decision.

## Revisit triggers

- **The gVisor/Kata PoC fails on the target node** (M3a). Decide: different hardware or kernel,
  a different RuntimeClass runtime, or an explicit Tier 2 production posture with the missing
  kernel boundary stated. Do not rename the tier.
- **The shared `memory/` volume cannot be satisfied** (no co-location, no RWX, or rename
  semantics break under the storage driver). Decide between dropping transcript shell editing
  (a product decision) and a sync/RPC design (a second source of truth to argue about).
- **Egress must be constrained** — compliance, an untrusted-code product, or repeated
  exfiltration incidents. Then a proxy/allowlist or `--network=none` tier is its own ADR;
  ADR 0004 trigger 2 is still the reference point.
- **Gateway authentication or a per-session ceiling becomes required** — multi-tenant hosting,
  metered resale, or an agent-container compromise in practice. That ends ADR 0003's
  no-auth-loopback assumption and needs a decision about where spend is counted.
- **`sandboxd` becomes the high-value target.** It runs the toolchain and holds namespace
  privileges inside its container. An escape, a CVE in the toolchain, or a platform that
  forbids the namespaces it needs moves the runtime question (Tier 3 everywhere, or a
  microVM provider) to the front.
- **A measured cost makes the split wrong for short tasks.** If per-command overhead or Pod
  cold start dominates real workloads, a warm pool (M5) or a local fast path is justified by
  the number, not by preference.
- **A deployment needs a platform this ADR excludes** (Swarm, KubeSolo, a scale-to-zero
  serverless runtime). Reopen with the deployment's constraints; "we support everything" is
  not the goal — a stated Tier is.

## Status and documentation

This ADR is **proposed**: M0 is in progress, the split is not implemented, and the shipped
runtime is still Tier 0. [docs/architecture.md](../architecture.md) describes today's shape
and the target boundary side by side; [docs/limitations.md](../limitations.md) carries the
status of each defect this ADR depends on. When M1/M2 land, those pages and this ADR's Status
move together.


## Revision 2026-12-13b: remote execution is a provider, not our daemon

The split this ADR proposes is still the direction, but the **remote implementation is not
ours**. `sandboxd` (and the UDS NDJSON protocol) is frozen as a local/reference backend and
must not grow into the production remote path. Production execution is a pluggable provider:

- **Kubernetes (K3s, Tier 3)**: OpenSandbox Kubernetes runtime with the `agent-sandbox`
  workload provider, gVisor/Kata RuntimeClass, warm pool, PVC for `/work` and
  `/state/sessions/<id>/memory`, NetworkPolicy/egress.
- **Single host (podman/Docker/Kiri, Tier 1)**: OpenSandbox Docker runtime; sandbox containers
  created by the lifecycle server, executed through `execd`.
- **Fallback**: `LocalSandbox` remains the default when no provider endpoint is configured;
  no silent downgrade from a configured remote provider.
- **Our code**: a thin `SandboxProvider`/`SandboxSession` SPI, capability declarations, and
  provider conformance tests. Isolation, lifecycle, process supervision, streaming and
  egress belong to the provider.

The long-form evaluation notes were moved out of the repository; this ADR records the
decision and the first-provider choice. The
`LIMES_SANDBOX=uds` path is deprecated; `LIMES_SANDBOX=opensandbox|auto|local` is the target.

## Update 2026-12-13c: Phase A — what is implemented, what is frozen, and the gates

The revision above moved remote execution to a provider. This block records what is actually in
the tree, so the decision and the status pages say the same thing; it changes none of the
decisions above. Where the two conflict, the revision and this block win over §1–§3's wording
(those sections still describe `sandboxd` as the remote path).

**The remote path is a provider.** `crates/host/src/sandbox.rs` carries the `Sandbox` trait plus
the `SandboxProvider`/`SandboxSession` SPI, honest `SandboxCapabilities`, and mock backends for
conformance; `HostState` keeps holding one `Arc<dyn Sandbox>` per session, so switching backends
costs no host or WIT change. `crates/host/src/sandbox_opensandbox.rs` is the first provider:
lifecycle (`POST /v1/sandboxes`, poll to `Running`, `DELETE`) plus `execd` (`/command` foreground
SSE, background commands, logs, `interrupt`), configured from `OPENSANDBOX_*`. It is covered by
mock-server conformance tests only — **no real OpenSandbox server has been exercised from this
environment.** `LIMES_SANDBOX=auto` picks OpenSandbox only when `OPENSANDBOX_ENDPOINT` is set and
otherwise stays `local`; a configured but unreachable provider fails the run instead of silently
running commands in the agent container.

**The local lightweight form is bubblewrap, and nsjail is not pursued.** `LIMES_LOCAL_SANDBOX`
is `none|auto|bwrap` (`none` default, `auto` recommended) with `LIMES_LOCAL_SANDBOX_NET`
`share|isolate`; it narrows the mount view and optionally the network without a second container.
It is defense in depth on the host kernel — no seccomp filter, no cgroup limits, and nested
user/PID namespaces are often denied where it runs — not a Tier. nsjail was evaluated and is
explicitly **not** pursued: it is a heavier, self-built option whose cgroup/seccomp role belongs
to the provider's secure runtime (`gVisor`/`Kata`), not to a local wrapper.

**`sandboxd` and UDS are frozen.** `crates/sandboxd`, `LIMES_SANDBOX=uds` and
`deploy/compose.sandbox.yaml` stay as a reference/local backend for tests and for environments
that cannot run a provider. They get no new protocol features and no new deployment path;
`LIMES_SANDBOX=tcp` is rejected at startup. The v1 protocol's gaps (no workdir, no `truncated`
field, no injected `$LIMES_TRANSCRIPT`) are documented limits of that backend, not a roadmap.

**Phase A is client work that needs no target machine.** Still open in this tree:
PVC/named-volume mode for the provider's volumes (today only host paths work, so Kubernetes
workdir and `memory/` sharing is not usable); the task-log contract (`Task.at` is an `execd`
URL, not a path a command can `cat`, and the WIT has no `task_logs`, so background output is
readable by the host client only); and lifecycle details (202 async create, endpoint token,
TTL/cleanup, server version pin). `deploy/opensandbox/` and `scripts/opensandbox-poc.sh` exist
as static templates and a PoC script, and `kubernetes.yaml` states the volume gap itself.

**Gates.** None of these has passed, so no deployment claim may outrun them.

| gate | passes when | consequence |
|---|---|---|
| **G1** | single-host OpenSandbox PoC: create/exec/files, volumes + transcript edit, background/interrupt/timeout, network isolation and gateway unreachability, on podman/Docker/Kiri | `opensandbox` becomes the single-host remote default; Phase B evidence recorded |
| **G2** | target-machine bwrap probes: user/PID/net namespaces and the toolchain behave | `LIMES_LOCAL_SANDBOX=auto` becomes a deployment default |
| **G3** | K3s + agent-sandbox workload provider + gVisor/Kata + PVC volumes + NetworkPolicy | Tier 3 may be claimed; a failure means an explicit Tier 2 with the missing kernel boundary stated |

Until G1–G3 pass, the shipped defaults stay `LIMES_SANDBOX=local` and
`LIMES_LOCAL_SANDBOX=none`; a deployment that sets the provider environment is running
experimental code, and `limes doctor` must show the backend it actually reached rather than a
tier it hopes for. The phase plan and acceptance table are in
The long-form plan notes were moved out of the repository; [limitations](../limitations.md)
carries the
status of each gap.

## Update 2026-12-13d: `sandboxd`, UDS and the split-executor profile are removed

The 2026-12-13b revision and the 2026-12-13c update kept the in-repo daemon as a frozen
reference backend. It is now **removed**, not frozen and not deprecated:

- **Gone:** `crates/sandboxd/`, `LIMES_SANDBOX=uds`, the host-side UDS client and wire protocol
  (`UdsSandbox`, `LIMES_SANDBOX_SOCKET`), `deploy/compose.sandbox.yaml`, `scripts/sandbox-smoke.sh`
  and the three shell suites that covered it (`tests/sandbox_uds_tests.sh`,
  `tests/sandbox_tasks_uds_tests.sh`, `tests/sandbox_deploy_tests.sh`).
- **Current contract:** `LIMES_SANDBOX` accepts `local`, `auto` or `opensandbox` (default
  `local`); `uds`, `tcp` and every other value are startup errors naming those three. The local
  lightweight form stays `LIMES_LOCAL_SANDBOX=none|auto|bwrap`. The only remote implementation
  in the tree is the provider client described in the update above; it is still mock-tested
  only, so G1–G3 remain open and this ADR's Tier claims are unchanged.
- **The sandbox image changes role:** `deploy/container/Containerfile.sandbox` is no longer a
  daemon image. It is the `limes-sandbox:dev` toolchain image the provider starts (no `limes`,
  no key, no service entrypoint); the provider injects its data plane.
- **Why:** a frozen backend nothing runs is maintenance debt and a second executor semantics
  to keep honest. The provider is the one remote path, so the docs, the tests and the image
  contract can state one thing. This removes the local/reference fallback for a deployment
  that relied on `LIMES_SANDBOX=uds`; `local`, `bwrap` or a provider are the replacements.
- **What stays as evidence:** `crates/host/tests/provider_conformance.rs` for the provider
  contract and `tests/local_sandbox_tests.sh` for the bwrap mode. Nothing about the decisions
  above changes: separation, the Tier table, the provider SPI, the gateway, open egress and the
  phase plan are as recorded; sections 1–3 and the c update's "frozen" wording are superseded
  on this one point (the daemon's existence), and are kept as the record of what was decided
  at the time.

## Update 2026-12-14: the contract is five imports

The agent contract moved from seven imports to five (`work`, `control`, `memory`, `llm`,
`state`, package `limes:agent@0.2.0`) by pure regrouping; nothing this ADR decided changed.
The mapping, the two renamed state accessors and the rebuild requirement are in the
2026-12-14 update of [ADR 0002](0002-rust-host.md).

## Update (2026-12-19): the consumer path, and where Wasm runs

Consumer deployments keep the container architecture and drop only K3s: Kiri/Docker/Podman
still run the agent+gateway container pair; shell commands stay inside the agent container,
narrowed per command by `bwrap` (`LIMES_LOCAL_SANDBOX=auto|bwrap` — a mount/PID view, not a
boundary). The OCI provider (OpenSandbox/K3s) and gVisor/Kata RuntimeClass remain the
production / strong-isolation options; they are not the consumer default, and no gVisor OCI
work is pursued for consumers.

Wasm execution is a **separate runtime**, not something Kiri executes: `wasmtime` is the
runtime family (reference implementation of the Component Model and WASI Preview 2/3, the
only runtime with the `component-model-async` the loop uses, cross-platform, same WIT
toolchain). It has two instantiations that stay apart:

- the **agent loop**: embedded in the Rust host, five imports, async component model — the
  host's engine, not a sandbox; externalizing it would turn the typed imports into a
  cross-process contract and buys nothing;
- **tools and Wasm workloads**: a separate runtime instance (`limes-toolhost` + `moonrun`
  today; P2 `WasmSandbox` on the wasmtime CLI/library) with its own `Engine`/`Store`/
  `Linker`, WASI-only, never the agent's linker. On the consumer path it runs in **its own
  container** managed by Kiri/Docker/Podman — its own network namespace (the gateway's
  loopback and the session directory are unreachable) plus the runtime's networks/DNS/ports
  — and the same image is a sidecar/Pod in the cloud. A standalone host wasmtime process is
  the fallback for a native/CLI deployment without a container runtime (trusted modules
  only). It is not nested inside the agent container: that would share the agent's network
  namespace and container. Kiri's shipped Wasm support is its plugin sandbox so far, not a
  general workload runtime; the artifact is kept portable for when it is. Single-host
  Kiri/Docker networks are NAT, not an egress firewall — that is the cloud's
  NetworkPolicy/CNI or a proxy on one host.

WIT does not change: the loop keeps `limes:agent@0.2.0` with five imports; tools stay
MCP/toolhost artifacts (no import); Wasm workloads need no sixth import (`work` is the
execution axis; P2 may add a `workload` variant to `work`, still five imports). The runtime
sits behind `work`/the provider SPI, never inside the guest.

Wasm is a language/runtime boundary, not a kernel boundary: wasmtime has had critical
sandbox escapes in 2026 (Cranelift/Winch, CVE-2026-115889 / CVE-2026-115893), so the runtime
is pinned and tracked, untrusted modules still get a separate process/container, and the
container/bwrap layers remain defense in depth. The runtime choice, placement, security
posture and revisit triggers (wasmtime 48 → 50+; Windows-native consumer; a second runtime
only for a concrete constraint) are in [Wasm workloads](../wasm-provider.md).

## Update (2026-12-20): wasmtime 48.0.11 → 51.0.2

The runtime moved from wasmtime 48.0.11 to **51.0.2**. 51.0.2 (released 2026-12-17) was the
latest stable, with 52.0.0 still a release candidate, and its MSRV 1.97 is below the toolchain's
1.100.1. It carries the late-2026 fixes: 51.0.1 fixed GHSA-6gh3-x826-qmwh (component
self-instantiation panic), GHSA-wpp4-fx5c-2pjv, GHSA-grwg-pjfq-cww7, GHSA-5465-gf7f-ghgp,
GHSA-ww46-ggg6-p7m4, GHSA-m52w-cccm-qw7c and GHSA-pv4f-cfmc-gph7 (Cranelift/GC/fuel/async-fiber
issues); 51.0.2 fixed GHSA-2fwf-9c8x-wc25 (GC heap corruption), GHSA-pjcp-54pf-p75p (Winch stack
pointer) and GHSA-gcf4-4grr-pjg8 (nested Wasm entry on an async fiber aborts the host). The tree
was still on 48.0.11 even though 48.0.12 had backported those last three, so this also stops
carrying an unpatched 48 line.

What stayed: the WIT contract is unchanged — `limes:agent@0.2.0`, exactly five imports, zero
WASI, and workloads still never use the agent's five-import linker. The guest bindings
(`kernel/gen-agent*`) and `scripts/gen-abi-shim.sh` did not change; `wit-bindgen 0.64.0` and
`wasm-tools 1.264.0` remain the pinned toolchain.

What changed: wasmtime 50 moved component-model-async to the latest spec (the `cancellable`
immediate left the intrinsics, `subtask.cancel` semantics were refined, `task.cancel` traps
before the cancel event, concurrent work yields periodically) and `Accessor::spawn` now takes an
async closure. The host source compiled unchanged on 51; the components were rebuilt against
the pinned toolchain.

Revalidation on 51.0.2 (2026-12-20): the full offline gates (`just check`, including the shell,
Rust and MoonBit suites), `just host-test` (including the `concurrency` and
`provider_conformance` tests), the scripted async smokes beyond the suites (work execute plus
background spawn/wait/cancel, a sub-agent with `--resume`, and the `local`/`bwrap` sandbox forms
where the environment allows), and an independent ABI/imports check (world `limes:agent@0.2.0`,
five imports, no WASI, the guest's async intrinsic inventory and bindings reproduction) all
passed. The rebuilt components are byte-identical to the pre-upgrade snapshot; no WIT,
guest-binding or ABI-shim change was needed.

Next trigger: wasmtime 52 stable or the next advisory. A bump is not a version bump alone — it
still means rebuilding every component and harness, re-running the full gates, the async smokes
and the ABI check. The 2026-12-19 revisit trigger (`wasmtime 48 → 50+`) is therefore satisfied;
the Windows-native consumer and second-runtime triggers are unchanged.

## Update (2026-12-20, priority): OpenSandbox real integration deferred

The `SandboxProvider` SPI, the OpenSandbox client and its mock conformance tests stay in the
tree, but real OpenSandbox deployment is not being integrated for now. The active
execution-sandbox work is the **local sandbox** (`bwrap` + per-command user/PID namespaces)
and the **Wasm sandbox** ([wasm-provider](../wasm-provider.md)); the tool plane
(`limes-forge` + `limes-toolhost`) already runs Wasm tools through WASI
([ADR 0017](0017-tool-artifacts-and-toolhost.md)). Tiers 1–3 and gates G1–G3 remain open and
unclaimed; nothing in this update removes the provider seam or changes the architecture.

## Update (2026-12-20): toolchain pins

`wit-bindgen` moved 0.64.0 → **0.64.1** (latest, 2026-12-11) in `.github/workflows/ci.yml`;
`wasm-tools` is already at the latest stable (1.264.0, 2026-12-02; also latest on crates.io).
For the MoonBit backend 0.64.1 output differs from 0.64.0 only by the generated-by header and
`ffi.mbt` block reordering (every changed file's non-header line multiset is identical), so the
committed `kernel/gen*` is kept as-is per "do not chase reorder churn"; rebuilding the
components with the 0.64.1 toolchain reproduces them byte-for-byte. The streaming feasibility
check on this stack is [ADR 0026](0026-streaming-observations-upstream-ready-deferred.md).

## Update (2026-12-20, later): WIT 0.3.0 and streaming

The `limes:agent@0.2.0` statements in the two updates above describe the pin/toolchain state
before Stage C landed. Later on 2026-12-20 the contract moved to **`limes:agent@0.3.0`**:
`execute-until` gained a pattern list and a hang window, and `work` gained `execute-stream` over
`exec-event`; the five imports, zero WASI, `exec-result` and the sandbox split are unchanged,
and every harness component was rebuilt against the new world.
[ADR 0027](0027-streaming-observations-implemented.md) records the streaming change and its
verification; the local and OpenSandbox backends are still the same two implementations.
