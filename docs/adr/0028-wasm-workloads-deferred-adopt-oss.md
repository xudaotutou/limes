# ADR 0028 — Wasm workloads: no in-house runtime; adopt a mature open-source one later

Status: accepted; the tool-plane M1 closed loop shipped and M2 (typed `tools`) was withdrawn by
[ADR 0029](0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)
Date: 2026-12-20

## Context

Three Wasm lines exist in Limes (ADR 0027 and [wasm-provider.md](../wasm-provider.md)): the
agent loop (a MoonBit component embedded in the host with the five typed imports); Wasm
**tools** (`limes-forge` → `limes-toolhost` + `moonrun`, exposed as MCP tools; ADR 0017/0018);
and Wasm **workloads** — running general Wasm modules behind the `work`/`SandboxProvider`
execution axis, designed as P0–P4 in wasm-provider.md but never implemented.

On 2026-12-20 the project decided not to build the third line in-house. A Wasm-workload
runtime is a runtime/product layer (WASI policy, fuel/epoch, module cache, supply chain,
conformance) that mature open-source runtimes and platforms already provide (wasmtime as a
CLI/library, WasmEdge, WAMR, SpinKube/containerd-wasm-shims, a K8s RuntimeClass, …); a
bespoke one would duplicate that work for a need that has not appeared. The active Wasm
deliverable is the **tool plane**: making the Wasm-tools loop (build → verify → serve →
register → discover → call → reuse) work end to end.

## Decision

1. **Do not build the P0–P4 Wasm workload layer in-house** (no `WorkloadArtifact`,
   `WasmSandbox`, `run_module`, module cache or `workload` variant now). The design in
   [wasm-provider.md](../wasm-provider.md) stays as the reference for constraints and
   candidate shapes; P0–P4 and gates W1–W5 become an **adoption checklist**, not a build plan.
2. **When a concrete Wasm-workload need appears, integrate a mature open-source runtime**
   behind the boundaries that already exist: the `work` execution axis and/or a separate
   container/process next to the agent (the consumer placement in wasm-provider.md). The
   invariants are the evaluation criteria and are not negotiable: a separate
   `Engine`/`Store`/`Linker` (WASI-only or narrower) — **never** the agent's five-import
   linker; a separate process/container for untrusted modules; digest verification and a
   preopen allowlist; fuel/epoch or an equivalent bound; no sixth WIT import unless the model
   must invoke a workload directly (then a `workload` variant on `work`, still five imports);
   and Wasm is never described as a kernel boundary.
3. **The active Wasm work is the tool plane closed loop** ([mcp.md](../mcp.md), ADR 0017):
   - *M1, operator-in-the-loop closed loop:* a build path (a builder environment carrying
     `limes-forge`, the MoonBit toolchain and `limes-toolhost`, plus a real meaning for the
     `forge` capability grant), toolhost service packaging (image + local-first/Compose
     wiring), one registration helper (manifest → console MCP registry entry + allowlist,
     idempotent), an end-to-end session test (session A builds and tests a tool → operator
     registers it → session B, tool-first, discovers and calls it), and a walkthrough.
   - *M2, native calls:* typed `tools` as the sixth import per ADR 0014 once its
     preconditions hold (WIT 0.4.0, every harness rebuilt, import audit, guest `tools`
     protocol/prompt, tests).
4. **OpenSandbox real integration remains deferred** (ADR 0009 update); the local sandbox
   stays the active isolation work alongside the tool loop.

## Consequences

- The local/OCI provider and the tool plane are unaffected; no code is removed. This
  supersedes the "Wasm sandbox" part of ADR 0009's 2026-12-20 priority update and the P0–P4
  build plan in wasm-provider.md.
- wasm-provider.md is marked deferred/reference. No Wasm workload code exists and none is
  planned; a future adoption reuses the file's security rule and placement notes.
- The tool plane takes the first runtime-side slot in the roadmap: the Wasm tools loop, not
  a new workload runtime, is what "Wasm" means for near-term delivery.
- Adopting an open-source runtime later is its own ADR with its own gates; it must not
  smuggle a sixth import or the agent's linker into an untrusted module.

## Update (2026-12-20): M1 shipped; M2 withdrawn

The tool-plane split in §3 is unchanged, and its two phases resolved on the same day:

- **M1 shipped** ([ADR 0029](0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)): the
  builder is the `limes:code-moonbit` image (forge + toolhost + MoonBit toolchain), the
  toolhost service image exists, `limes-toolhost register` writes the console registry,
  the console hot-reloads registry edits, the local-first MCP env wiring is documented and
  tested, and the end-to-end session test runs in `just check`.
- **M2 is withdrawn, not pending.** The project rejected the typed `tools` sixth import as not
  a clean design ([ADR 0014](0014-tools-capability.md) update); the constrained `limes-mcp`
  bridge stays the call path and the five-import contract stays final. The no-sixth-import
  rule for Wasm workloads in §2 is unaffected.

The Wasm **workloads** deferral in §1–§2 stands: only the tool plane shipped; no workload
runtime, artifact model or `workload` variant is planned in-house.
