# Using MoonBit async to change what the harness can do

Async does not make a single agent turn faster. It changes two things the synchronous
design structurally cannot do: **the guest can keep several operations in flight**, and
**one host can drive many sessions without a process each**. Both were measured on this
machine (wasmtime 48.0.11, MoonBit 0.1.20261126, wit-bindgen 0.64.0) — see the ABI notes below.
The gates and ABI notes were re-validated on wasmtime 51.0.2 (2026-12-20), before the WIT
0.3.0 streaming change ([ADR 0027](adr/0027-streaming-observations-implemented.md)); the
numbers below remain the 48.0.11 measurements. Current pins: wasmtime 51.0.2, wit-bindgen
0.64.1, wasm-tools 1.264.0; the contract is `limes:agent@0.3.0`.

## What was measured

A spike component with `step-sequential` and `step-parallel`, both running two commands
that each `sleep 1`, on a host built with `component-model-async` + tokio:

```
[  2023 ms] sequential: two 1s commands took 2.022821048s
[  3036 ms] parallel:   the same two commands took 1.01252035s
```

The guest spawned both async imports with `background_group.spawn(...)` and awaited both.
**2.02 s → 1.01 s** for the same work, decided by the guest, not by a harness rule.

And one host driving two independent sessions, one blocked on a 2 s command:

```
[     0 ms] both sessions dispatched (A: 2s command, B: 0.1s command)
[   120 ms] session B finished (exit 0) after 119.56506ms
[  2020 ms] session A finished (exit 0) after 2.019897344s
```

B finished at 120 ms, while A was still running: no head-of-line blocking, one process, one
event loop. Wall clock is the same as two processes would give; the difference is that this
host can also share a budget, a meter and warm instances across sessions.

## What async is worth, ranked

Only the first two are capability changes. The third is an operations change.

### 1. Guest-side concurrency (capability)

In the synchronous design `executor.execute` blocked the guest, so the model could only do one
thing at a time and had to write a shell script to batch. With async, the guest can issue N
commands and await them together:

```wit
interface executor {
    record exec-result { exit-code: u32, output: string }
    execute: async func(shell: string, timeout-s: u32) -> exec-result;
}
```

MoonBit side (the pattern the spike proved):

```moonbit
let a = background_group.spawn(async fn() -> ExecResult { @executor.execute(cmd_a, 600) })
let b = background_group.spawn(async fn() -> ExecResult { @executor.execute(cmd_b, 600) })
let ra = a.wait()
let rb = b.wait()
```

What it buys the model: build and test at the same time, several searches at once, a
download overlapping a compile — without inventing a shell script to background them. The
harness records both results in one turn instead of two.

### 2. Streaming observations (capability)

With the async ABI's `stream` types, output reaches the guest while a command runs. The shape
that shipped (WIT 0.3.0, [ADR 0027](adr/0027-streaming-observations-implemented.md)) is an
event stream carrying the terminal result, not bare `stream<string>`:

```wit
variant exec-event { chunk(string), finished(exec-result), failed(string) }
execute-stream: async func(shell: string, timeout-s: u32, hang-s: option<u32>)
  -> result<stream<exec-event>, string>;
```

The guest can notice a build failing 40 s into a 5-minute job instead of at the barrier — the
difference between "wait and hope" and "react" — and drop the stream when it has seen enough
(the host kills the command's process group). Upstream was never the blocker: wasmtime 51.0.2
lists `component-model-async` as **Tier 1** (fuzzed; a default cargo feature since 48) with
`StreamReader`/`StreamProducer`, backpressure and cancellation, and wit-bindgen 0.64.x's
MoonBit backend generates the read/write bindings. A throwaway spike on 51.0.2 (a MoonBit guest
plus a host producer fed by a live `sh -c`) delivered chunks as they arrived, let the guest
stop early (1–5 ms from decision to child-group kill) and cancelled an in-flight read cleanly;
[ADR 0026](adr/0026-streaming-observations-upstream-ready-deferred.md) records that spike.

What this changes is *who decides* mid-command (guest/harness stateful policy vs one host
substring), not what the model sees: the model still runs at turn boundaries and receives the
result at the end of the turn. `stop_on` already reacted host-side while a command ran; the
guest loop now also reads chunks, stops on a pattern list in list order, and the host keeps a
live log for `limes watch`.

### 3. Many parked instances on one thread pool (the real reason)

This is the only capability the async ABI has that nothing else provides, and it is where the
project is going: **a model that spawns sub-agents**.

A sub-agent is another instance of the same component with its own store, its own transcript
and its own budget share. On a synchronous ABI each parked sub-agent needs a thread; on the
async ABI they are fibers. Measured in `crates/host/tests/concurrency.rs`: six instances parked on a
one-second command finish in ~1.4 s and the thread count does not move.

Two consequences worth being precise about:

- **The CLI does not use it for concurrent root sessions.** `limes run` is one root session
  per process on purpose: how many independent tasks run at once belongs to the operator
  (more containers), not to the runtime. Sub-agents are the instances that park on the pool:
  a session tree's children share one driver thread, so a sub-agent costs a store and a fiber.
  A built-in fan-out was tried and removed — it cannot restart one session
  independently, give each its own log, or let the operator pick the concurrency.
- **The sub-agent case is different from that removed fan-out**, and the difference is who
  decides. Fan-out decided concurrency for the operator; sub-agents let the model decide
  inside its own task, exactly as `execute-many` does for commands. The harness supplies the
  mechanism, never the number.

So async is a substrate with two users today: guest-side policy over a live command stream
(Stage C) and parked sub-agents. The test above is what keeps the parked-instance claim
honest, and it is also the acceptance criterion for sub-agents.

### Sub-agents: implemented (v0.12)

The spike below became the feature. `subagents` is a WIT interface with the same shape as
`jobs`, and the driver it describes is `crates/host/src/subagents.rs`: one thread per session tree,
created lazily when the session starts, driving every child store it is asked to run.

Measured on the shipping build: a parent with four sub-agents runs on **10 threads** (9 for
one session before sub-agents existed), so a sub-agent costs a store and a fiber, not a
thread.

Cancellation is the sharp edge. Aborting a child's future skips its own cleanup, so `cancel`
kills the process groups first, then aborts, then finishes the child's `meta.json` itself —
and it is idempotent, because a session ending cancels every child including the ones that
already finished.

### Feasibility of sub-agents (spike, measured)

A spike (`/root/dev/spike/nested`, not shipped) answered the one question that could have
made sub-agents impossible: **can a host function of one store drive another instance of the
same component?**

It can, with one constraint and one happy surprise.

**Constraint: `run_concurrent` refuses to recurse.** wasmtime guards it with a
*thread-local* flag (`check_recursive_run` over `component_async_tls` in
`runtime/component/concurrent.rs`), so calling it from inside a parent's event loop panics with
`Recursive StoreContextMut::run_concurrent calls not supported` — regardless of it being a
different store. The workaround is to drive the child from **another thread**.

> **Update (2026-12-20, wasmtime 51.0.2):** the recursion guard is now per-store
> (`event_loop_running`, checked by `StoreOpaque::check_event_loop_not_running`) and returns an
> error instead of panicking; it still refuses recursion, and the worker-thread driver below
> stays the design (the host calls `run_concurrent` only outside guest entry). 51.0.2 also
> fixes GHSA-gcf4-4grr-pjg8 (nested Wasm entry on an async fiber aborts the host).

**Surprise: one thread is enough for all of them.** Because the guard is set and reset
around each poll, a single-threaded executor can multiplex many children's
`run_concurrent` futures. Measured: **4 nested agents on one driver thread in 3.2 ms**. So
sub-agents keep the property that justified async in the first place — the count of parked
agents does not become the count of threads.

That fixes the shape of the feature:

- a **driver** (one thread with a current-thread runtime) owns every running sub-agent store
  and polls them together;
- a parent's `subagent.spawn` host call registers a child with the driver and returns a
  handle immediately — it never drives the child itself, which is what the panic forbids;
- `subagent.wait` parks the parent's fiber; the driver is what makes progress;
- results, budget and cancellation cross through the driver, which is also the natural place
  to enforce "a cancelled parent kills its children".

## What it does not buy

- **No faster turn.** The model call is the latency; async cannot overlap reasoning with
  itself.
- **No better decisions.** The loop, memory policy and deadlines stay in the guest either
  way; async only widens what "act" can mean.
- **No escape from the container.** Privileged effects are still host imports.

## Implemented (v0.4): Stage A

Stage A is in the tree: `execute`, `complete` and `run` are `async func`, the host uses
`component-model-async` + tokio. The library API drives several sessions in one process
(`limes::agent_host::Runtime::run` is `&self`, so callers can `join!` two of them — the
concurrency test does), while the CLI stays one root session per process on purpose. Measured on the shipping shape (static musl binary):

```
two sessions, each waiting 1.5 s : 1656 ms together   (serial would be >3000 ms)
host binary                      : 12.0 MB static musl (was 11.2 MB)
agent component                  : 145 KB at the time of this measurement (was 96 KB; the current
                                   components are ~250 KB after the harness split and later additions)
```

Stage B (`execute-many`) is implemented too: a reply may carry
`{"action":"exec","commands":[...]}`, the host spawns them with a tokio `JoinSet`, and the
results come back in input order inside one turn. Measured through the real host: two 1 s
commands finish in ~1.15 s together, versus ~2 s serial. Stage C (streams) shipped with WIT
0.3.0: `execute-stream` carries chunks and a terminal result, the guest loop reads them and
can drop the stream to stop the command, and `execute-until` gained a pattern list and a hang
window ([ADR 0027](adr/0027-streaming-observations-implemented.md)).

Stage A (as designed, now implemented) — async plumbing:

```wit
interface agent {
    run: async func(task: string) -> result<string, string>;
}
interface executor {
    execute: async func(shell: string, timeout-s: u32) -> result<exec-result, string>;
}
interface llm {
    complete: async func(messages: string) -> result<string, string>;
}
```

Stage B — **implemented in v0.5**: the model asks for it in its reply.

```wit
interface executor {
    record command { shell: string, timeout-s: u32 }
    /// Runs every command concurrently; results are in input order.
    execute-many: async func(commands: list<command>) -> list<result<exec-result, string>>;
}
```

Stage C — **implemented in WIT 0.3.0** ([ADR 0027](adr/0027-streaming-observations-implemented.md)).
The shape that shipped is an event stream carrying the terminal result, not bare
`stream<string>`:

```wit
record exec-result { exit-code: u32, output: string, stopped-early: bool }
variant exec-event { chunk(string), finished(exec-result), failed(string) }
execute-stream: async func(shell: string, timeout-s: u32, hang-s: option<u32>)
  -> result<stream<exec-event>, string>;
execute-until: async func(shell: string, timeout-s: u32,
                          stop-on: list<string>, hang-s: option<u32>)
  -> result<exec-result, string>;
```

The outer `result` covers a failure to start; `chunk` events are raw output as it arrives;
exactly one `finished` or `failed` event ends the stream. Dropping the stream early stops the
command's process group (the host records `stopped_early`); the guest loop builds its
early-stop note from the chunks it saw, and a stream that closes without a terminal event
becomes a `[harness]` message. The rest of the agent loop still changes little: `run`,
`execute` and `complete` are `async`; the memory, meter and protocol modules are pure
functions.

## Cost, measured where possible

| item | sync today | async (spike) |
|---|---|---|
| wasmtime feature | `component-model` | `component-model-async` — Tier 1 on wasmtime 51 (fuzzed; default cargo feature since 48; labelled "very incomplete" before 50, now only off-by-default extensions carry that caveat) |
| host runtime | std threads, no runtime | tokio (`rt-multi-thread`, `process`) |
| host binary | 11.2 MB static musl | 25.7 MB static musl (measured) |
| guest | no runtime | ships `async-core` (scheduler/task group) in the component |
| new failure modes | — | pooled fiber limits, concurrent-state assertions, a `should_panic` re-entrancy edge in wasmtime's own tests |

## musl check (done)

The shipping image is static musl, so the spike was rebuilt for
`x86_64-unknown-linux-musl` and both measurements repeated on the static binary:

```
$ ldd target/x86_64-unknown-linux-musl/release/muxhost
        statically linked

[  2027 ms] sequential: two 1s commands took 2.026125378s
[  3039 ms] parallel:   the same two commands took 1.012142765s

[     1 ms] two sessions dispatched (A: 2s, B: 0.1s)
[   118 ms] session B done (exit 0)
[  2021 ms] session A done (exit 0)
[  2022 ms] both sessions done in one process
```

Same numbers as glibc, with no libc dependency. Size: **25.7 MB** static musl for the async
spike host versus **11.2 MB** for today's synchronous `limes` — the async feature, tokio and
the fiber/stream code roughly double the host.

A separate deployment detail surfaced while checking: upstream's **musl** `wasmtime` CLI is
*dynamically* linked against musl + `libgcc_s`, not static like our host. An image that runs
it therefore needs `libgcc`; Alpine already supplies it, which the image smoke test proves
(inside the container, `orbit version` prints `freeorbit-kernel 0.7.0`, i.e. wasmtime really
executed). The Containerfile still asks for `libgcc` explicitly rather than depending on a
transitive dependency that could change.

## Decision

**Migrated.** The synchronous design was the right default while one process served one
session and the guest had nothing to do while waiting; that stopped being true when the guest
needed to fan work out and the host needed to keep several sessions alive without a thread
each. Stages A, B and C are in the tree (`execute`, `execute-until`, `execute-stream`,
`execute-many`, `complete`, `run`, `prompt` and `version` are `async func`; the host serves
them with `component-model-async` and tokio). Stage C (streams) shipped with WIT 0.3.0:
`execute-stream` returns `result<stream<exec-event>, string>`, the guest loop reads chunks and
can drop the stream to stop the command, and `execute-until` gained a pattern list and a hang
window ([ADR 0027](adr/0027-streaming-observations-implemented.md)). What streaming changes is
who decides mid-command — guest/harness policy can now be stateful — not what the model sees:
it still runs at turn boundaries.

The cost accepted is explicit: a wasmtime feature that 51.0.2 lists as Tier 1 but was labelled
"very incomplete" when this design was chosen (a default cargo feature since wasmtime 48; this
host enables it on the engine), a tokio dependency, ~0.8 MB on the static binary and ~50 KB on
the component.

What did **not** survive: the parallel shell runtime. There is one runtime, so there is one
set of semantics for budget, resume and errors.

## Verification still owed before relying on it

1. ~~**musl**~~ — done above; both measurements reproduce on the static binary.
2. **Fiber limits under load**: N sessions waiting on long commands consume stacks; find the
   practical N for a cheap VPS. A spike measured 400 sessions each parked 3 s on a host call:
   wall time stayed at 3 s, RSS grew ~11 MB (~28 KB/session), and the process used 9 threads
   regardless of N — encouraging, but that was a standalone binary, not this host, and it is
   not a test in the suite yet. The open question is the configured pool (`total_stacks`,
   `total_memories`), which fails at instantiation rather than degrading when exhausted.
3. **async-core maturity**: MoonBit's async runtime is new; fuzz the guest loop with
   cancellation and timeouts before trusting it with long commands.

## ABI notes (measured)

These are the mechanics behind the measurements above; the older standalone note is merged
here.

- `async func` in WIT parses and generates bindings for both Rust and MoonBit; a MoonBit
  guest can await an async import and a Rust host can serve it without blocking. The ABI
  depends on `component-model-async`, a default cargo feature since wasmtime 48 (this host
  enables it on the engine); wasmtime 51.0.2 lists it as **Tier 1** (fuzzed), and the old
  *"very incomplete"* caveat now applies to off-by-default extensions
  (`error-context`, more async options, async-stackful, threading, memory64, fixed-length
  lists).
- The naming trap: an async WIT import needs `func_wrap_concurrent`, and an async-lifted
  export is called with `call_concurrent` inside `store.run_concurrent`.
  `func_wrap_async`/`call_async` are for **sync** WIT functions whose host side waits.
- A MoonBit async component runs on the stock `wasmtime` CLI; the musl host is static, but
  upstream's musl `wasmtime` CLI is dynamically linked against `libgcc_s`, so an image that
  ships it must install `libgcc`.
- Still open: wasmtime's pooled-stack/re-entrancy edge cases (some are `should_panic` in
  debug builds), and host stream/future API gaps (no `close()` on producer/consumer traits, no
  cancel of a host-initiated future read, no graceful value for a cancelled host async call).
- Streams: host `StreamReader`/`StreamProducer`, backpressure (`Destination`) and cancellation
  (`finish=true` → `Cancelled`) exist and were exercised end-to-end on 51.0.2 (a MoonBit guest
  consuming live `sh -c` output; see [ADR 0026](adr/0026-streaming-observations-upstream-ready-deferred.md)).
  Limes now uses them for `execute-stream` (WIT 0.3.0,
  [ADR 0027](adr/0027-streaming-observations-implemented.md)): the host serves the import
  through `HostWithStore` with a `StreamReader::new` over a `StreamProducer<HostState>` fed by
  `VecBuffer<ExecEvent>`; a guest drop or `finish=true` cancels the pump, which kills the
  command's process group. Stage C added no engine feature. Still open: `error-context` is the
  one WIT feature the MoonBit generator cannot handle (`todo!()`), the host stream/future API
  gaps above, and the default per-store fiber cap (`max_fibers` 64), which bounds how many
  streams can be parked at once.
