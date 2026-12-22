# Wasm workloads in the execution provider

**Status: deferred — no in-house runtime (ADR 0028).** The shipped provider is OCI/command-only.
The agent loop is already a Wasm component; that is a different layer, with the same word. On
2026-12-20 the project decided *not* to build the P0–P4 Wasm-workload layer in-house: when a
concrete Wasm-workload need appears, a mature open-source runtime is adopted behind the same
boundaries. This page is kept as the reference for the invariants, placement and adoption
checklist ([ADR 0028](adr/0028-wasm-workloads-deferred-adopt-oss.md)); the workload code
(P0–P4) is not written and is not planned.

**Priority (2026-12-20).** Real OpenSandbox integration and in-house Wasm workloads are
deferred: the OpenSandbox client and mock conformance tests stay in the tree; the active
execution-sandbox work is the **local sandbox** (`bwrap` + per-command namespaces). The
**Wasm tools closed loop** (`limes-forge` + `limes-toolhost`; ADR 0017, roadmap item 1)
shipped its M1 on 2026-12-20 ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md));
[mcp.md](mcp.md#the-tool-loop-closed) records the remaining person steps and limits, and no
typed `tools` import is planned.

## Scope

The extension is a second artifact/runtime behind the same provider SPI:

```
agent ──work.run(...)──► SandboxProvider ──► OCI image
                                      └──► Wasm runtime (wasmtime/WasmEdge)
```

No sixth WIT import is required. `work` is the execution axis; a Wasm workload is another
kind of execution. If only host tools/sub-agents use Wasm, WIT does not change at all.

## What exists, what is missing

| layer | state |
|---|---|
| agent loop as Wasm | shipped: MoonBit component, WIT 0.3.0, wasmtime 51, WASI preview2 |
| provider SPI / OCI | shipped: local + mock, and an OpenSandbox client (mock-tested; real integration deferred); lifecycle, execd, volumes, network policy |
| Wasm runtime (independent) | tools: `limes-toolhost` + `moonrun` (shipped; managed locally by the console or run as an external service); a `WasmSandbox` for `work` is **absent and not planned in-house** (ADR 0028) |
| Wasm workload | **deferred** (ADR 0028): no in-house artifact model, `run_module`, WASI policy, fuel/epoch or module cache; adopt a mature open-source runtime when a need appears |
| supply chain / conformance | OCI digest only; no Wasm digest/signature/cache or Wasm provider tests |

## Runtime choice and placement (2026-12-19)

**wasmtime is the runtime family.** It is the reference implementation for the Component
Model and WASI Preview 2/3 (WASI 0.3.0 final was released 2026-06-11 and first shipped by
wasmtime 46; 43–45 shipped only a release candidate; wasmtime 51 bundles 0.3.0), it is the only
runtime with the `component-model-async` the agent loop uses, it is embeddable and ships a CLI,
and it is the toolchain the WIT side already assumes (`wit-bindgen`, `wasm-tools`; pinned
`wit-bindgen` 0.64.1, `wasm-tools` 1.264.0). It is cross-platform (Linux, macOS, Windows).
Alternatives exist for other axes — WasmEdge for edge/GPU/AOT, WAMR for tiny or embedded,
wazero for Go hosts, wasmi for fast-start embedding, Wasmer for its registry — and none is
needed for the two shapes here; add one only when a concrete constraint (size, GPU, no
wasmtime build) demands it.

The runtime has **two instantiations that must stay apart**:

1. **The agent loop — embedded in the Rust host.** `crates/host` embeds wasmtime 51 and
   instantiates the MoonBit component with the five typed imports; the imports are in-process
   host capabilities with an async component model. This is the host's engine, **not** a
   sandbox runtime: externalizing it would turn `work`/`control`/`memory`/`llm`/`state` into
   a cross-process contract (a new protocol for streams, cancellation, budget and task
   handles) and the external process would have to implement the imports anyway, i.e. become
   the host. It stays embedded.
2. **Tools and Wasm workloads — a separate runtime instance.** Its own `Engine`/`Store`/
   `Linker`, WASI-only or narrower, never the agent's five-import linker. Tools already run
   this way through `limes-toolhost` + `moonrun`; the P2 `WasmSandbox` should use the
   wasmtime CLI/library of the same version family, behind the `Sandbox` SPI and `work`.
   The separate instance is what makes the runtime reusable and keeps untrusted modules out
   of the agent's process.

**Placement for consumer deployments.** The container architecture does not change:
Kiri/Docker/Podman still run the agent+gateway container pair, and consumer simply drops
K3s. Shell commands stay inside the agent container, narrowed per command by `bwrap`
(`LIMES_LOCAL_SANDBOX=auto|bwrap`: a mount/PID view, not a boundary).

The Wasm runtime is **separate from the agent container** and, for the consumer path, runs
in **its own container managed by the same runtime** (Kiri/Docker/Podman): a small
`limes-toolhost`/`WasmSandbox` service image carrying the wasmtime runtime, the WASI-only
linker, digest check, preopens, fuel/epoch and the module cache, on the session network.
That gives it its own network namespace — it cannot reach the gateway's loopback or the
session directory — and it inherits the runtime's networking (Kiri's networks, DNS, ports
and local domains; Compose networks; the cloud's Pod network) and container
lifecycle/resources. It also makes the consumer path work on Windows and macOS through
Kiri's Linux VM without a native host wasmtime build, and the same image becomes a
sidecar/Pod in the cloud. A **standalone host wasmtime process** is the fallback for a
native/CLI deployment with no container runtime: same artifact and policy, but the host's
network and no container boundary, so it is for trusted modules; an untrusted module still
needs a process/container.

Do **not** put the Wasm runtime inside the agent container. It would share the agent's
network namespace (the gateway on loopback stays reachable), the container that holds
`limes` and the session state, and the same runtime, and it would give up the network
separation the separate container buys. Wasm-in-OCI (P1) is an option for a *separate*
sandbox image, not for nesting the runtime into the agent.

**Kiri today.** Kiri's shipped Wasm integration is its **plugin** system (`kiri-plugin.toml`
runs a `plugin.wasm` in a Wasmtime sandbox) and its published direction on Wasm components;
public Kiri releases do not yet expose a general Wasm-workload runtime. The plan therefore
does not depend on a Kiri Wasm API: the runtime is a portable OCI image/process, and when
Kiri ships a Wasm workload runtime the same artifact can move under it by swapping the
shell. Single-host Kiri/Docker networks are ordinary NAT, not a firewall: "Kiri's network
management" here means the network namespace, DNS, ports and local domains, not an egress
ACL — egress policy is the cloud's NetworkPolicy/CNI (or a firewall/proxy on one host).
`.wasm` + manifest + WASI policy are runtime-agnostic, so the same artifact moves from the
local container to a cloud sidecar/Pod; that is the cloud-portability path.

**Security posture.** Wasm is a language/runtime boundary, not a kernel boundary, and the
most mature runtime is not infallible: wasmtime disclosed critical sandbox escapes in 2026
(Cranelift/Winch backends, CVE-2026-115889 / CVE-2026-115893). So the runtime is pinned, its
advisories are tracked, and a module that is not trusted still runs in a separate
process/container; `bwrap` and the session container remain defense in depth. Do not
describe a Wasm workload as kernel-isolated.

**Revisit triggers.**

- **wasmtime upgrade.** The tree pins 51.0.2 (2026-12-20;
  [ADR 0009](adr/0009-execution-sandbox-split.md)); upstream is at 51 stable, with 52 at
  release-candidate, and WASI 0.3.0 has been final since wasmtime 46. The next bump triggers on
  52 stable
  or the next advisory. An upgrade means rebuilding every component and harness against the new
  runtime, re-running `just check`, the harness conformance and `tests/local_sandbox_tests.sh`,
  and re-checking WIT/ABI behaviour — not a version bump alone. It is the standing security task
  for this layer; track advisories.
- **Windows-native consumer.** The separate runtime needs a Windows build (wasmtime has
  one; `moonrun`/the host's Windows path is untested) or a Kiri container wrapper before a
  consumer can run Wasm without WSL.
- **A second runtime** only with a concrete requirement (edge/GPU, tiny footprint, a host
  without a wasmtime build); otherwise one runtime family keeps one CVE and upgrade surface.

## Security rule

A Wasm workload must **never** be loaded with the agent's five-import linker: it would get
`work`, `memory`, `llm`, `control` and `state`. It needs a separate `Engine`/`Store`/`Linker`,
WASI-only or a narrower ABI, no Limes imports, fuel/epoch and memory limits, a preopen
allowlist, default-deny network, and — for untrusted modules — a separate process/container.
Wasm is a language/runtime boundary, not a kernel boundary.

## Reference plan (the adoption checklist, not a build plan)

If a mature open-source runtime is adopted later, these are the layers and gates to map it
onto; the invariants above are the evaluation criteria.

- **P0 — artifact model.** `WorkloadArtifact::{OciImage, WasmModule}`, `SandboxSpec`,
  capability flags (`supports_wasm`, `wasi_preview2`, `supports_fuel`, `supports_epoch`,
  `supports_module_cache`, `supports_preopens`). Provider-layer only; no WIT change.
- **P1 — Wasm-in-OCI.** Sandbox image carries `wasmtime`; a module arrives by volume/URL and
  the model invokes it through `work.execute`. No WIT change; isolation is the container plus
  the runtime. This is the first delivery.
- **P2 — WasmSandbox.** Separate engine/linker (wasmtime CLI/library, separate process or
  host, not the agent's engine), WASI-only, `run_module(...) -> {stdout, stderr, exit,
  fuel_used}`, epoch cancellation, preopen allowlist, digest pin, module cache. If the model
  must invoke it directly, add a `workload` variant to `work`; still five imports.
- **P3 — K8s Wasm runtime.** A Wasm-capable RuntimeClass (containerd-wasm-shims/SpinKube) for
  the sandbox Pod; deployment work, not a guest capability.
- **P4 — supply chain.** OCI Wasm artifacts, digest/signature, cache, fuel/CPU metering,
  exec-record entries, Wasm conformance.

## Adoption gates (if a runtime is adopted)

| gate | evidence |
|---|---|
| **W1** | Wasm-in-OCI: a task whose command invokes `wasmtime`; file/exit visible, session done |
| **W2** | `WasmSandbox`: typed run, fuel/epoch cancel, preopen allowlist, digest pin |
| **W3** | untrusted module in a separate process/container; agent linker unreachable |
| **W4** | provider conformance covers OCI + Wasm; OCI tests unregressed |
| **W5** | K8s Wasm RuntimeClass PoC (only if P3 is wanted) |

## Non-goals

- no `wasm` WIT import;
- no dynamic module loading into the agent's host;
- no WASI networking by default;
- no claim that Wasm replaces process/container isolation;
- no replacing the OCI provider.

## Related

[Architecture](architecture.md) · [Deploying](deploy.md) · [ADR 0009](adr/0009-execution-sandbox-split.md)
