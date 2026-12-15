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
make console-image # build the console image (needs podman)
make ui           # build the browser UI into build/ui (MoonBit -> one ES module)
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

Everything the Makefile builds lands under `build/`: `build/components/` holds the `minimal`
and `plan` components (and the core wasm they are made from), `build/fixtures/` holds the pure
kernel component, and `build/gateway/` holds the native gateway binary. That is separate from
Cargo's root `target/` and from moon's `_build/`, which are toolchain output.

## MoonBit modules and tests

The MoonBit side is three modules, each a `moon.mod` that picks its own backend with
`preferred_target`, so a per-module `moon` command takes no `--target` flag:

| module | `preferred_target` | what it is |
|---|---|---|
| `kernel/` | `wasm` | the kernel component |
| `gateway/` | `native` | the credential gateway, one static binary (needs a C toolchain) |
| `ui/` | `js` | the browser bundle, one static ES module (needs node for its tests) |

The root `moon.work` names all three, so one command from the repository root covers the
workspace: `moon check`, `moon build`, `moon test` each pick every module's own backend
(`moon test` prints one `Total tests` line per backend) and write to the single `_build/`.

```bash
make moon-check     # moon check --deny-warn across the workspace
make moon-test      # moon test across the workspace (wasm + native + js)
make moon-info      # pkg.generated.mbti for all three modules
make moon-info-check # fail if the tracked first-party interfaces drifted (runs in make check)
make moon-info-update # refresh the tracked interfaces after an intentional API change
make moon-fmt       # format first-party sources
make moon-fmt-check # report formatting drift; runs in make check
make ui-check       # moon check ui (the UI module alone)
make gateway        # the static gateway binary (tests are not in the release build)
```

MoonBit tests live next to the code in `*_test.mbt` (blackbox: the package's public API) and
`*_wbtest.mbt` (whitebox: its private members). The gateway's 40 tests live in
`gateway/src/*_wbtest.mbt` (config, auth/tags, route, ledger, MCP), split out of `main.mbt`. `make check` runs `make moon-check` and `make moon-test` before the shell
suites, so a workspace or toolchain failure is the first thing the loop reports. The type
check runs with `--deny-warn` for all three modules. Two warning classes are silenced where
they come from code we do not own: `kernel/async-core` silences `deprecated` in its own
`moon.pkg` (core 1.0 renamed `Set::add` -> `insert` and `@ref.new` -> `Ref(x)`; the aliases
still compile, and the README says not to hand-edit the vendored sources), and the generated
FFI packages silence `unused_async` through `scripts/gen-abi-shim.sh`. No first-party package
warns.

A fresh checkout needs network once for the UI's pre-1.0 mooncakes dependencies: `moon test`
fetches them on first use, and CI warms the registry with `( cd ui && moon update )`
before `make moon-test`. The kernel and gateway modules have no third-party dependency
(`gateway/` imports only core) and stay offline.

Public interfaces are gated: the six first-party `pkg.generated.mbti` files are tracked,
`make moon-info-check` runs in `make check` after the tests, and a drift fails the loop with
the changed files; run `make moon-info-update` after an intentional API change and commit the
result. Formatting is gated: `make moon-fmt-check` runs in `make check` (and CI), after the tests.
The canonical form was applied in one migration commit (mostly `Int`/`UInt` ->
`Int32`/`UInt32` annotations, which are the same type by alias, and the redundant explicit
aliases in `moon.pkg` imports), so the check is whitespace-only from here on. Its scope is
first-party source only: generated `kernel/gen*`, vendored `kernel/async-core` and the
`kernel/interface` / `kernel/world` bindings are excluded.

`moon` writes build output to a `_build/` directory, so two runs on the same workspace in one
checkout can collide: pass `--target-dir <dir>` (e.g. `moon test --target-dir /tmp/limes-moon`)
to keep a scratch run out of it. Because the root `moon.work` names all three modules, every
artifact lands in the workspace `_build/` at the repository root, under the module's own
name: `_build/<target>/release/build/limes/{kernel,gateway,ui}/...` — those are the paths the
`make kernel`, `make gateway` and `make ui` recipes copy from.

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
crates/host/src/main.rs            the CLI entry point
crates/host/src/cli.rs             run / sessions / show / watch / say / stop / ship / adopt / doctor
crates/host/src/agent_host.rs      the imports: process, batch, stop_on, disk, HTTP, meter
crates/host/src/tasks.rs           background tasks and sub-agents, one driver thread per tree
crates/host/src/llm.rs             provider shapes, retries, error codes, context discovery
crates/host/src/exec_log.rs        the chained record of every command the host started
crates/host/src/budget.rs          one spend ceiling for a whole session tree
crates/host/src/reaper.rs          subreaper: adopt, sweep and reap what a command left behind
crates/host/src/workspace.rs       the disposable workspace: copy in, diff out
crates/host/src/kernel_host.rs     drives the kernel test fixture
crates/host/src/sessions.rs        session layout, meta.json, the per-session flock
crates/host/tests/concurrency.rs   regression: sessions overlap, one owner per session
crates/session/                     the one reader of a session directory (timeline, human channel)
crates/console/                     the control plane: API, auth, ownership, quotas, launchers
ui/                                 the browser UI: MoonBit + luna, one static ES module
crates/mcp/                         limes-mcp: JSON-RPC through the gateway, no credential here
crates/audit/                       limes-audit: verify, summarize, export, seal a chained file
gateway/moon.mod                  the gateway module (`preferred_target = "native"`)
gateway/src/main.mbt              the credential gateway (MoonBit native): forwards model
                                  calls, holds the key
build/components/                 the `minimal` and `plan` components (and their core wasm)
build/fixtures/                   the kernel component, built but never shipped
build/gateway/                    the native gateway binary (`make gateway`)
tests/                            offline checks + mock OpenAI endpoint and mock provider
deploy/                           Compose, Kubernetes, the console, and the ephemeral override
deploy/container/Containerfile    Alpine + static limes + gateway + mcp + audit + both components
deploy/container/Containerfile.toolbox  the shipped image + jj, deliberately no git:
                                        manual only, never in a release (ADR 0007)
deploy/container/entry.sh         waits for the gateway when keyless, then execs limes
deploy/container/run.sh           hardened two-container run: agent + credential sidecar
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
