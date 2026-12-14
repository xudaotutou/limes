# Wasm workloads in the execution provider

**Status: planned, not implemented.** The shipped provider is OCI/command-only. The agent
loop is already a Wasm component; that is a different layer, with the same word.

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
| agent loop as Wasm | shipped: MoonBit component, WIT 0.2.0, wasmtime 48, WASI preview2 |
| provider SPI / OCI | shipped: local + OpenSandbox + mock; lifecycle, execd, volumes, network policy |
| Wasm workload | **absent**: no artifact model, `run_module`, WASI policy, fuel/epoch, module cache |
| supply chain / conformance | OCI digest only; no Wasm digest/signature/cache or Wasm provider tests |

## Security rule

A Wasm workload must **never** be loaded with the agent's five-import linker: it would get
`work`, `memory`, `llm`, `control` and `state`. It needs a separate `Engine`/`Store`/`Linker`,
WASI-only or a narrower ABI, no Limes imports, fuel/epoch and memory limits, a preopen
allowlist, default-deny network, and — for untrusted modules — a separate process/container.
Wasm is a language/runtime boundary, not a kernel boundary.

## Work

- **P0 — artifact model.** `WorkloadArtifact::{OciImage, WasmModule}`, `SandboxSpec`,
  capability flags (`supports_wasm`, `wasi_preview2`, `supports_fuel`, `supports_epoch`,
  `supports_module_cache`, `supports_preopens`). Provider-layer only; no WIT change.
- **P1 — Wasm-in-OCI.** Sandbox image carries `wasmtime`; a module arrives by volume/URL and
  the model invokes it through `work.execute`. No WIT change; isolation is the container plus
  the runtime. This is the first delivery.
- **P2 — WasmSandbox.** Separate engine/linker, WASI-only, `run_module(...) -> {stdout,
  stderr, exit, fuel_used}`, epoch cancellation, preopen allowlist, digest pin, module cache.
  If the model must invoke it directly, add a `workload` variant to `work`; still five imports.
- **P3 — K8s Wasm runtime.** A Wasm-capable RuntimeClass (containerd-wasm-shims/SpinKube) for
  the sandbox Pod; deployment work, not a guest capability.
- **P4 — supply chain.** OCI Wasm artifacts, digest/signature, cache, fuel/CPU metering,
  exec-record entries, Wasm conformance.

## Gates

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
