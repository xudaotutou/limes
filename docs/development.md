# Development

## Development loop

Keep the loop local and cheap; CI is a gate, not a build farm. The console is the one crate
whose release profile carries LTO and `codegen-units = 1` (a ~40 s relink after a one-line
change), so it has its own inner loop: edit with `make console-check`, and build a release
binary only when you need one.

```bash
make check        # build the components + every offline check (~1 min, no key, no network)
make kernel       # MoonBit -> core wasm -> both components + the kernel fixture
make host         # limes for local work (glibc, fast iteration)
make host-musl    # the static musl binary that ships
make gateway      # the credential gateway, static (MoonBit native; needs gcc + ar)
make bindings     # regenerate kernel/gen, gen-agent and gen-agent-plan after editing the WIT

make console-check # type-check the control-plane API: the inner loop, sub-second once warm
make console      # the control-plane API, release with LTO (glibc, for local work)
make console-dev  # the same, debug: when you need a binary to run by hand
make console-musl # the same, static, for the console image
make ui           # build the browser UI into ui/dist (MoonBit -> one ES module)
make ui-check     # type-check the UI without building it
make mcp          # limes-mcp: the client the model runs for external tools
make audit        # limes-audit: verify, summarize, seal a chained ledger

make image        # Alpine image: limes + gateway + mcp + audit + both components (~28 MB)
make image-toolbox  # manual only: the shipped image + jj 0.48.0, no git (~63 MB; needs `image`)
make smoke-model  # one task against a real endpoint; skips unless LIMES_API_KEY is set
```

Each crate also has its own test target — `make console-test`, `make mcp-test`,
`make audit-test`, `make session-test` — and the suites that need a server start one on ports
the operating system picks (`tests/ports.sh`), so they can run in parallel with a build.

`make host-agent TASK="..." WORKDIR=...` builds the host and runs one session against a real
model; `make run-hardened` does the same inside the two hardened containers.

## MoonBit workspace and tests

The MoonBit side is three artifacts. The root `moon.work` workspace contains the **kernel**
(the wasm component). `ui/` is its own js-target module and `gateway/gateway.mbtx` is a
standalone single-file package, so neither is a workspace member: each has its own commands.

```bash
make moon-check   # moon check at the root (the kernel, default wasm target)
make moon-test    # the kernel, the UI's js tests (node) and the gateway's native tests
make ui-check     # cd ui && moon check --target js (the UI module)
make gateway      # the static gateway binary (tests are not in the release build)
```

MoonBit tests live next to the code in `*_test.mbt` (blackbox: the package's public API) and
`*_wbtest.mbt` (whitebox: its private members). `make check` runs `make moon-check` and
`make moon-test` before the shell suites, so a workspace or toolchain failure is the first
thing the loop reports. The type check runs with `--deny-warn` for all three sets. Two warning classes are silenced
where they come from code we do not own: `kernel/async-core` silences `deprecated` in its own
`moon.pkg` (core 1.0 renamed `Set::add` -> `insert` and `@ref.new` -> `Ref(x)`; the aliases
still compile, and the README says not to hand-edit the vendored sources), and the generated
FFI packages silence `unused_async` through `scripts/gen-abi-shim.sh`. No first-party package
warns.

A fresh checkout needs network once for the UI's pre-1.0 mooncakes dependencies: `moon test`
under `ui/` fetches them on first use, and CI warms the registry with `( cd ui && moon update )`
before `make moon-test`. The kernel and gateway sets resolve from the committed lockfile/cache
and stay offline.

`moon` writes build output to the project root's `_build/` (and to each module's `_build/` for
standalone files), so two runs in one checkout can collide: pass `--target-dir <dir>`
(e.g. `moon test --target-dir /tmp/limes-moon`) to keep a scratch run out of the tree's
`_build/`.

## Layout

```
kernel/wit-agent/world.wit        the agent contract (imports + run/prompt/version)
kernel/wit/world.wit              the pure kernel contract, for the test fixture
kernel/loop/loop.mbt              the agent loop, in the guest (async), parameterised by a Profile
kernel/agent/agent.mbt             the `minimal` harness: an entry package over the loop
kernel/harnesses/plan/plan.mbt     the `plan` harness: the same loop, a different policy
kernel/src/protocol.mbt           typed action compilation and validation
kernel/src/prompt.mbt             everything the model sees, ~450 words
kernel/gen-agent/, kernel/gen-agent-plan/, kernel/gen/
                                  wit-bindgen output (committed; make bindings re-applies)
host/src/main.rs                  the CLI entry point
host/src/cli.rs                   run / sessions / show / watch / say / stop / ship / adopt / doctor
host/src/agent_host.rs            the imports: process, batch, stop_on, disk, HTTP, meter
host/src/tasks.rs                 background tasks and sub-agents, one driver thread per tree
host/src/llm.rs                   provider shapes, retries, error codes, context discovery
host/src/exec_log.rs              the chained record of every command the host started
host/src/budget.rs                one spend ceiling for a whole session tree
host/src/reaper.rs                subreaper: adopt, sweep and reap what a command left behind
host/src/workspace.rs             the disposable workspace: copy in, diff out
host/src/kernel_host.rs           drives the kernel test fixture
host/src/sessions.rs              session layout, meta.json, the per-session flock
host/tests/concurrency.rs         regression: sessions overlap, one owner per session
session/                          the one reader of a session directory (timeline, human channel)
console/                          the control plane: API, auth, ownership, quotas, launchers
ui/                               the browser UI: MoonBit + luna, one static ES module
mcp/                              limes-mcp: JSON-RPC through the gateway, no credential here
audit/                            limes-audit: verify, summarize, export, seal a chained file
gateway/gateway.mbtx              the credential gateway (MoonBit native): forwards model
                                  calls, holds the key
tests/fixtures/                   the kernel component, built but never shipped
tests/                            offline checks + mock OpenAI endpoint and mock provider
container/Containerfile           Alpine + static limes + gateway + mcp + audit + both components
container/Containerfile.toolbox   the shipped image + jj, deliberately no git:
                                  manual only, never in a release (ADR 0007)
container/entry.sh                waits for the gateway when keyless, then execs limes
container/run.sh                  hardened two-container run: agent + credential sidecar
deploy/                           Compose, Kubernetes, the console, and the ephemeral override
skills/jj/SKILL.md                the model's jj instructions: local only, no git, no remote
bench/                            deterministic tasks, two timeout arms, a four-harness
                                  comparison, the three harness arms, and the numbers in
                                  docs/benchmarks.md
```

## Licence

The project is Apache-2.0, not MIT: `LICENSE` at the root is the licence text, and `NOTICE`
carries the attribution and the bundled third-party licences. The vendored
`kernel/async-core` async runtime keeps its own Apache-2.0 copy and its per-file headers, and
the wasmtime embedded in `limes` is Apache-2.0 with the LLVM exception; `NOTICE` names both.

