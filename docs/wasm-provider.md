# Wasm workloads in the execution provider

**Status: planned, not implemented.** This page records the design and the gap analysis for
running **Wasm modules as sandbox workloads**, alongside OCI images. No Wasm workload code is
in the tree; the shipped provider is OCI/command-only. The agent loop itself is already a
Wasm component — that is a different layer, with the same word.

## Scope

A provider deployment today runs **OCI images** and exposes commands:

```
agent ──work.execute(...)──► SandboxProvider ──► OpenSandbox lifecycle + execd ──► OCI container
```

The extension under consideration is a second artifact/runtime:

```
agent ──work.run(workload)──► SandboxProvider ──► OCI container
                                              └──► Wasm runtime (wasmtime/WasmEdge)
```

The agent protocol does **not** need a sixth import for this. The guest's `work` is the
execution axis; a Wasm workload is another kind of execution, not another capability. If the
model must invoke Wasm directly, `work` gains a workload variant; if Wasm is used only by host
tools/sub-agents, the WIT surface does not change at all.

## What already exists

| layer | state |
|---|---|
| agent loop as Wasm | **shipped**: MoonBit component, WIT `0.2.0`, wasmtime 48, `wasi-preview2` |
| provider SPI | **shipped**: `Sandbox`/`SandboxProvider`/capabilities, local + OpenSandbox + mock |
| OCI workload | **shipped**: lifecycle create with `image.uri`, volumes, network policy, execd |
| Wasm workload | **absent**: no artifact model, no `run_module`, no WASI policy, no fuel/epoch |
| supply chain | OCI image digest/version pin only; no Wasm module digest/signature/cache |
| conformance | OCI/mock provider tests; no Wasm provider tests |

## Why the agent's seven-import linker must not be reused

The host's wasmtime instance links `work`, `control`, `memory`, `llm` and `state`. An arbitrary
Wasm workload must **never** be loaded with that linker: it would receive the agent's own
capabilities (execute commands, read the transcript, call the model). A Wasm workload needs:

- a separate `Engine`/`Store`/`Linker`, WASI-only or a narrower host ABI;
- **no** Limes imports;
- `fuel`/epoch limits for CPU, a memory limit, and a preopen allowlist;
- default-deny network and filesystem;
- for untrusted modules, the runtime in a separate process/container (wasmtime bugs are then
  contained by the same boundary as any other sandbox).

## Proposed work

### P0 — artifact/workload model (design + types)

Add to the provider layer, not to WIT first:

```rust
enum WorkloadArtifact {
    OciImage { reference: String, digest: Option<String> },
    WasmModule { source: WasmSource, digest: String, kind: WasmKind },
}

struct SandboxSpec {
    artifact: WorkloadArtifact,
    runtime: RuntimeKind,          // Oci | Wasm
    resources: Resources,
    wasi: Option<WasiPolicy>,      // preopens, env, network, fuel/epoch
    volumes: Vec<Volume>,
}
```

Capabilities grow: `supports_wasm`, `wasm_component`, `wasi_preview2`, `supports_fuel`,
`supports_epoch`, `supports_module_cache`, `supports_preopens`, `supports_wasm_network`.

### P1 — Wasm-in-OCI (fastest usable form)

The sandbox image carries `wasmtime`/`WasmEdge`; a module arrives by volume or URL and the
model invokes it through `work.execute`:

```
wasmtime run --dir /work /work/tool.wasm -- args
```

This needs **no WIT change** and no new provider API; isolation is the OCI container plus the
Wasm runtime. It is the recommended first delivery because it makes "the provider runs Wasm"
true operationally without pretending to be a first-class Wasm sandbox.

What it does not give: module digest verification, fuel/epoch policy, typed stdout/exit,
preopen allowlist, module cache, or a non-shell invocation path.

### P2 — WasmSandbox (native Wasm workload)

A `WasmSandbox` session behind the same provider SPI:

- separate wasmtime Engine/Store/Linker; WASI-only;
- `run_module(module, args, stdin, env, preopens, fuel, timeout)` returning
  `{ stdout, stderr, exit, fuel_used }`;
- cancellation via epoch interruption (not process-group SIGKILL);
- module cache/precompilation; digest pin;
- run in a separate process/container for untrusted modules.

If the model needs to invoke it directly, extend `work` with a `workload` variant:

```wit
variant workload { shell(string), wasm(wasm-module, wasi-policy) }
```

Still five imports. If only host tools/sub-agents use Wasm, leave WIT untouched.

### P3 — K8s Wasm runtime (optional)

K3s with a Wasm-capable RuntimeClass (`containerd-wasm-shims`, SpinKube, or a wasmtime shim):
the sandbox Pod runs the Wasm workload, the provider passes `runtimeClassName`/artifact, and
NetworkPolicy applies as for OCI Pods. This is deployment work, not a new guest capability.

### P4 — supply chain and evidence

OCI artifacts for Wasm modules, digest/signature, module cache, per-call fuel/CPU metering,
exec-record entries, and a Wasm provider conformance suite.

## Acceptance gates

| gate | evidence |
|---|---|
| **W1** | Wasm-in-OCI: `limes` runs a task whose command invokes `wasmtime`, file/exit visible, session done |
| **W2** | `WasmSandbox`: typed run, fuel/epoch cancellation, preopen allowlist, module digest pin |
| **W3** | untrusted module in a separate process/container; the agent's linker is not reachable |
| **W4** | provider conformance covers OCI + Wasm; no regression in OCI tests |
| **W5** | K8s Wasm RuntimeClass PoC (only if P3 is wanted) |

## Explicit non-goals for the first slice

- no `wasm` WIT import;
- no dynamic module loading into the agent's host;
- no WASI networking by default;
- no claim that Wasm is a kernel boundary (it is a language/runtime boundary; process/container
  isolation still applies);
- no replacing the OCI provider — Wasm is additive.

## Related

- [Architecture](architecture.md) — the provider boundary and the five imports.
- [Deploying](deploy.md) — OpenSandbox profiles and the toolchain image.
- [ADR 0009](../docs/adr/0009-execution-sandbox-split.md) — the provider decision.
