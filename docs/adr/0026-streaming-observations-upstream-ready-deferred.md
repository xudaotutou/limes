# ADR 0026 — Streaming observations: upstream is ready, Limes defers Stage C

Status: accepted
Date: 2026-12-20

Update (2026-12-20): **superseded by [ADR 0027](0027-streaming-observations-implemented.md).**
The deferral below is history. Stage C was implemented as WIT `limes:agent@0.3.0`
(`execute-until` with a pattern list + hang window, `execute-stream` over `exec-event` with the
event/result shape recommended here), together with the two cheaper steps named in §4: the
live chunk log for `limes watch` and multi-pattern/hang matching in the host. The upstream
analysis, the spike measurements and the cleanup lesson in this ADR still stand; the
"deferred on cost/benefit" decision and the `0.2.0` statements describe what was true when
this ADR was written.

## Context

[async-architecture.md](../async-architecture.md) proposed "Stage C": an
`execute-stream: async func(shell: string, timeout-s: u32) -> stream<string>` in
`limes:agent/work`, so the guest can observe command output while it runs instead of waiting
for the barrier. It was left out because wasmtime's `component-model-async` support was
labelled *"very incomplete"* and the loop was thought unable to observe mid-command output.

On 2026-12-20, on the pins after [ADR 0009](0009-execution-sandbox-split.md)'s wasmtime update
(wasmtime **51.0.2**, wit-bindgen **0.64.1**, wasm-tools **1.264.0**), both halves were re-checked
and an end-to-end spike was run (throwaway, in `/tmp`; not committed).

### Upstream is ready in principle

- **wasmtime 51.0.2** lists `component-model-async` as **Tier 1** (fuzzed; a default cargo
  feature since wasmtime 48, enabled on the engine by this host). The *"very incomplete"*
  caveat older notes quoted is gone from
  `Config::wasm_component_model_async`; it now attaches only to off-by-default extensions
  (`error-context`, more async options, async-stackful, threading, memory64, fixed-length
  lists), not to `async func` / `stream` / `future`.
- Host stream API present: `StreamReader`, `StreamProducer`, `StreamConsumer`, `StreamResult`,
  `GuardedStreamReader`, backpressure via `Destination`, cancellation (`finish=true` →
  `StreamResult::Cancelled`), `LinkerInstance::func_wrap_concurrent`, and `bindgen!` host traits
  through `HostWithStore` (the path Limes already uses).
- **WASI 0.3 (P3)** is final: 0.3.0 released 2026-06-11 (0.3.1 on 2026-08-11), first shipped by
  wasmtime 46 (43–45 shipped only a release candidate); 51 bundles 0.3.0. Informative only:
  Limes imports no WASI, so the planned stream is a plain Component Model `stream<T>`.
- **wit-bindgen 0.64.1**'s MoonBit backend generates `@async-core.Stream[T]` for imports and
  exports (`read`/`drop`, read count capped at 64 per canonical allocation), including
  `stream<record>`, nested streams and `future<T>`; 0.64.1 changed nothing for MoonBit streams.
- Residual upstream gaps (none blocking the spike): `error-context` is off by default and the
  MoonBit generator hits `todo!()` on it; streams combined with fixed-length lists bail; the
  host producer/consumer traits have no `close()` hook (#12091); no cancel of a host-initiated
  future read (#12090); no graceful return value for a cancelled host async call (#12766);
  `Val` unsupported in the stream/future dynamic API (#11161); `bindgen!` `WithStore` cannot
  await host async work inside an imported async fn (#15424 — Limes uses `HostWithStore` /
  `Accessor`, not hit); `max_fibers` defaults to 64 per store (#14971).

### The spike

A reduced WIT (`spike:streaming@0.1.0`: import `execute-stream(shell, timeout_s) ->
stream<string>`; export `run(shell, timeout_s, stop_on) -> string`), a MoonBit guest built with
wit-bindgen 0.64.1 + wasm-tools 1.264.0, and a Rust host on wasmtime 51.0.2. The producer was a
`StreamProducer<VecBuffer<String>>` fed by a real `sh -c` child's stdout (reader thread → queue
+ waker; group SIGKILL on cancel/drop). Both host wirings ran: direct `func_wrap_concurrent` +
`StreamReader::new`, and the Limes-style `bindgen!` + `HostWithStore`.

- **Full drain:** chunk 1 consumed at 2007 ms, chunk 5 at 3013 ms, stdout EOF at 3273 ms, guest
  returned at 3274 ms — the first chunk was observed ~1.27 s before the producer finished.
- **Guest stops on a match at chunk 2:** chunk 2 delivered at 3789 ms, producer dropped and the
  child process group killed/reaped at 3790 ms, guest returned at 3795 ms. Decision to release
  took 1–5 ms; chunk cadence dominates. For comparison, host-side `stop_on` already kills an
  otherwise-10 s command at ~0.6 s.
- **In-flight read cancelled by a second guest task:** the producer got
  `poll_produce(finish=true)` and returned `StreamResult::Cancelled`; the group was killed and
  the guest returned `cancelled-read`.
- Clean exits, no leftover children. Killing only `sh` leaves `sleep` holding the stdout pipe
  (~250 ms EOF delay), so group kill is required — Limes already does this.
- Compile-checked shapes: `stream<exec-event>` (a variant), `result<stream<string>, string>`, and
  a record holding a stream — all pass wasm-tools, the MoonBit bindings and wasmtime
  `bindgen!`.

## Decision

1. **Retire the stale "very incomplete" claim** for the async proposal in the docs
   (async-architecture, architecture, limitations, roadmap); state the real residual caveats
   (extensions, host API gaps, the 64-fiber default, MoonBit generator limits) and correct the
   WASI 0.3 timing to final 0.3.0 at wasmtime 46.
2. **Keep Stage C deferred — on cost/benefit, not feasibility.** The model only runs at turn
   boundaries, so mid-command chunks can influence *guest/harness policy*, not what the model
   sees during the command; `stop_on` already reacts to output while a command runs (host-side
   match → group kill → partial output). The spike shows no end-to-end latency win for
   substring matching; the genuinely new capability is *who decides* (guest-side stateful
   policy vs one host substring) and concurrent/multi-stream composition. The cost is real:
   WIT bump `limes:agent@0.2.0 → 0.3.0` (all harness components rebuilt, six generated binding
   trees, `check_imports.sh`), a host `execute_stream` across the sandbox implementations with
   cleanup-on-event-loop risk, guest-loop changes and tests — roughly **3–5 focused dev-days**,
   ~700–1200 hand-written lines.
3. **If Stage C is built, use an event/result shape, not bare `stream<string>`:**
   ```wit
   record exec-result { exit-code: u32, output: string, stopped-early: bool }
   variant exec-event { chunk(string), finished(exec-result), failed(string) }
   execute-stream: async func(shell: string, timeout-s: u32) -> result<stream<exec-event>, string>;
   ```
   Bare `stream<string>` loses `exit-code` / `truncated` / `stopped-early` and turns start
   errors into traps; the `result` covers start failures and the `failed` event covers
   mid-stream failures. Still five imports; the WIT version bumps.
4. **Cheaper first steps, no WIT change:** (a) richer host-side matching in
   `execute_until` / `run_shell_watch` — multiple patterns, hang detection — since the host
   already holds the bytes; (b) live chunk logging for `limes watch` / the console from the
   host (observable progress, no model or WIT change). Do these before Stage C.
5. **Revisit triggers:** a harness needs guest-side stateful mid-command policy (multiple
   patterns, hang detection beyond `stop_on`), concurrent or multiple streams, or the model
   needs to observe output mid-command; or streaming is explicitly requested. Do not drop the
   option — the stack demonstrably works on 51.0.2.

## Consequences

- The docs now describe the async proposal / streaming as they are on wasmtime 51.0.2; the
  old scare quote is retired. No WIT or API change; `limes:agent@0.2.0` stays.
- The verified stack for any future streaming work: wasmtime 51.0.2, wit-bindgen 0.64.1,
  wasm-tools 1.264.0, and Limes' own `kernel/async-core` stream support. The spike is not
  committed; its design and measurements are recorded above.
- The spike's cleanup lesson is recorded for whoever implements it: the producer's `Drop`
  runs on wasmtime's event loop, so cleanup must be group-kill + bounded wait/detached reaper,
  never a blocking join.
