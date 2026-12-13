# AGENTS.md

Guidance for AI agents working here. This is a map, not the manual: every statement should
point at a file you can open. Limes v0.17.0, Apache-2.0 ([LICENSE](LICENSE), [NOTICE](NOTICE)).

## What this is

- **One human task, one container.** `limes` runs one root session in it; a session tree
  lives in that process; several tasks are several containers, never a built-in scheduler.
- **The agent loop lives in a MoonBit WebAssembly component**
  (`limes-agent.component.wasm`): the loop, its memory policy and its time budget are guest code.
- **The Rust host supplies only capabilities** a component cannot have — processes, disk,
  sockets — plus persistence and metering, and decides nothing about the task.
- **The provider key lives in a gateway sidecar** sharing only the agent's network namespace,
  so the model's `bash -lc` commands cannot reach it.
- Read [README.md](README.md), then [docs/architecture.md](docs/architecture.md) for the four
  boundaries; [docs/development.md](docs/development.md) has the detailed layout.

## Repository map

| path | what it is |
|---|---|
| `crates/` | the five Rust crates, one Cargo workspace: root `Cargo.toml`, one `Cargo.lock`, one `target/`. `host/`, `console/`, `session/`, `mcp/` and `audit/` live under it, so every cargo command runs from the repository root. |
| `crates/host/` | `limes`: Rust binary embedding wasmtime 48; serves the component's imports, persists sessions, calls the model, meters spend. CLI in `crates/host/src/main.rs` and `crates/host/src/cli.rs`; capability implementations in `crates/host/src/agent_host.rs`; tasks/sub-agents in `crates/host/src/tasks.rs`. |
| `kernel/` | the MoonBit components: `loop/` the one loop implementation (entries in `agent/` for the `minimal` harness and `harnesses/plan/` for the `plan` one), `src/` protocol and prompt, `interface/` the import packages, `wit/` + `wit-agent/` the contracts, `gen/` + `gen-agent/` + `gen-agent-plan/` committed wit-bindgen output, `async-core/` the vendored MoonBit async runtime (own Apache-2.0 headers). |
| `gateway/` | the credential gateway: a MoonBit module (`gateway/src/main.mbt`, `preferred_target = "native"`) that holds the key, forwards HTTP, runs no command. [ADR 0003](docs/adr/0003-isolation-gateway.md). |
| `crates/session/` | `limes-session`: the one Rust reader of a session directory. |
| `crates/console/` | `limes-console`: control-plane JSON API over that reader; no provider key; starts sessions through a `Launcher`. [ADR 0006](docs/adr/0006-console-control-plane.md). |
| `ui/` | browser UI: MoonBit + luna, one static ES module served by the console. |
| `crates/mcp/`, `crates/audit/` | `limes-mcp` (JSON-RPC client through the gateway, no credential); `limes-audit` (independent verifier for hash-chained ledgers and exec records). |
| `skills/`, `human/` | the read-only skill catalog; the one file a person writes (`inbox.jsonl`, mounted read-only). |
| `deploy/` | Compose/Kubernetes/ephemeral manifests and, in `deploy/container/`, the images: `Containerfile` (runtime, +`.toolbox`), `Containerfile.console` (control plane + UI), `entry.sh`, hardened two-container `run.sh`. |
| `tests/`, `bench/` | offline shell suites, mocks and fixtures (`tests/harness_conformance.sh` runs the same contract against every harness); deterministic benchmark tasks and the harness-arms runner (`bench/harness-arms.sh`, the numbers in [docs/benchmarks.md](docs/benchmarks.md)). |
| `scripts/` | `check_imports.sh`, `check-docs.sh`, `check-deploy-state.sh`, `workspace-scan.sh`, `gen-abi-shim.sh`, `mooncc`. |
| `docs/` | prose docs and `docs/adr/`; indexed by the Documentation table in README.md. |
| `build/` | build output, git-ignored: `build/components/` (the `minimal` and `plan` components), `build/fixtures/` (the kernel fixture), `build/gateway/` (the native gateway binary) and `build/ui/` (the console's static UI bundle). |
| `.github/workflows/` | `ci.yml` runs `make check` plus the UI wire test; `release.yml` builds the image on a tag. |

There is no `tui/`: the full-screen TUI was removed in v0.14; `limes watch` / `say` / `stop`
are the terminal door now.

## Build and test

The Makefile puts the usual toolchain locations on PATH itself (MoonBit, `~/.cargo/bin`,
`~/.local/bin`). CI pins versions in `.github/workflows/ci.yml`.

| command | does | needs |
|---|---|---|
| `make check` | every offline shell suite + every crate's Rust tests + the MoonBit tests | a previous `make host`; moon, wasm-tools, cargo, python3, node |
| `make host` | builds `limes` for local work (builds the kernel first) | cargo; wasmtime is slow on first build |
| `make kernel` | MoonBit → core wasm → the `minimal` component, the `plan` harness component and the kernel fixture (`build/components/`, `build/fixtures/`) | moon, wasm-tools |
| `make bindings` | regenerates `kernel/gen*` from the WIT, then re-applies the shim | wit-bindgen |
| `make moon-check` | `moon check --deny-warn` in `kernel/`, `gateway/` and `ui/` (each module on its own `preferred_target`) | moon |
| `make moon-test` | the kernel's wasm tests, the gateway's native tests and the UI's js tests | moon, node, a C toolchain |
| `make moon-fmt` / `make moon-fmt-check` | format / check first-party MoonBit sources; the check runs in `make check` (see Tests) | moon |
| `make moon-info` / `make moon-info-check` | write / verify the six tracked first-party `pkg.generated.mbti` files; the check runs in `make check` | moon |
| `make moon-info-update` | refresh those tracked interfaces after an intentional public-API change | moon + git |
| `make console-check` / `make console-dev` | the console's inner loop: type-check (~1 s warm) or a debug binary; its release profile has LTO, so `make console` costs ~40 s | cargo |
| `make console-test`, `make session-test`, `make mcp-test`, `make audit-test` | one crate's tests | cargo (+ moon for the gateway) |
| `make ui` / `make ui-check` | builds / type-checks the browser bundle | moon (JS target) |
| `make gateway` | the static MoonBit gateway binary | moon (native) + gcc/ar |
| `make host-musl`, `console-musl`, `mcp-musl`, `audit-musl` | static Linux binaries for the image | rustup musl target + musl-gcc |
| `make image` / `make image-toolbox` | the Alpine image / the shipped image + jj; `make run-hardened` runs it | podman, all musl builds, network for the base image |
| `make console-image` | the console image: static console binary + `build/ui` + kubectl | podman, `make console-musl`, `make ui` |
| `make host-agent TASK="..." WORKDIR=...` | one real session | a host build; optionally a real key |
| `make smoke-model` | one task against a real endpoint; skips without a key | `LIMES_API_KEY` + `LIMES_MODEL` |

`make check` and the crate test targets are offline and key-free. To run a session offline, use
a scripted model:
`LIMES_MOCK=/tmp/mock.txt LIMES_AGENT_COMPONENT=$PWD/build/components/limes-agent.component.wasm limes run "..."`.

## Changing the WIT contract

The contract is `kernel/wit-agent/world.wit` (`kernel/wit/world.wit` for the pure kernel
fixture). Change it in this order:

1. edit the WIT;
2. `make bindings` — wit-bindgen regenerates `kernel/gen-agent/` and
   `kernel/gen-agent-plan/`, then `scripts/gen-abi-shim.sh` re-applies the hand-written
   shims; `make kernel` builds both components. Its output ordering is not stable between
   runs, so reorder-only churn in `kernel/gen*` is expected: validate, do not chase the diff;
3. update the guest (`kernel/agent/agent.mbt`, `kernel/src/`);
4. implement the host side in `crates/host/src/`;
5. extend the tests (`tests/host_tests.sh`, crate test modules) and run `make check`;
6. update the docs (`docs/architecture.md`, `docs/development.md`, README) and, if the shape
   changed, add an ADR update rather than rewriting an old ADR.

`sh scripts/check_imports.sh` (`make check-imports`) is the gate: the shipped agent component
must import **exactly the seven typed capabilities** — `executor`, `control`, `tasks`, `memory`,
`llm`, `config`, `meter` — and **zero WASI**. The expected list lives in that script. Adding an
import is a security decision, not plumbing: the list and the docs change together, deliberately.

## Hard invariants — never break these

- **Seven typed imports, no WASI in every agent component.** The deployment rests on the guest
  being unable to spawn processes, open sockets or read the key. A harness is a policy over
  the same loop, never an extra capability: `crates/host/` loads `LIMES_HARNESSES` components with
  the same linker, and `tasks.spawn(kind=agent)` must name one of them.
- **One root session per process, one human task per container.** No scheduler, no session
  multiplexer, no global budget shared across processes. Parallelism inside a task is the
  model's business.
- **The model owns `transcript.json`.** The host reads it fresh and writes back exactly what
  `memory.write` was given (atomic rename); it never re-serialises its own copy over the model's
  edits. It is memory, not evidence.
- **The provider key never enters the agent container.** It lives in the gateway sidecar, which
  runs no command and makes no decision.
- **Spend evidence is the gateway's hash-chained `usage.jsonl`**, outside the sandbox's reach.
  `meta.json` is a display convenience; the transcript is the model's draft.
- **The host decides nothing about the task.** No per-command approval, fixed timeout or policy
  in the gateway; refusals belong in the environment (no credential, no route, a throwaway
  workspace). A host-side compactor that rewrites the model's memory is a bug.
- **The exec record (`exec.jsonl`) is the host's word, not proof against a hostile model.**

## Tests

- Shell suites live in `tests/<area>_tests.sh`, run from the repo root with `sh`. They use the
  `ok` / `bad` / `check` helpers, count failures and exit non-zero; `tests/tmp.sh` and
  `tests/ports.sh` give temp dirs and free ports. A new suite must be wired into the `check`
  recipe in the Makefile (the lead owns it — ask, don't edit it).
- Offline and deterministic: no model API, no network, no container. Scripted model via
  `LIMES_MOCK`; local mock servers (`tests/mock_llm.py`, `tests/mock_mcp.py`,
  `tests/mock_upstream.py`); fixtures built by `make kernel`.
- Rust unit tests live in each crate; integration tests in `crates/host/tests/` and `crates/console/tests/`.
  The UI wire test (`node ui/test/wire.test.mjs`, node + jsdom) runs in CI, not `make check`;
  `make smoke-model` is the only path that touches a real key — never make a test require one.
- MoonBit tests live next to the code in `*_test.mbt` (blackbox: the package's public API) and
  `*_wbtest.mbt` (whitebox: the package's private members) and run with `moon test`. The
  MoonBit side is three modules, each declaring its backend in `moon.mod` with
  `preferred_target`: `kernel/` (wasm, the root `moon.work` workspace names it), `gateway/`
  (native) and `ui/` (js). A workspace cannot mix backends, so `make moon-test` runs three
  per-module sets — `cd kernel && moon test`, `cd gateway && moon test` (needs a C toolchain)
  and `cd ui && moon test` (needs node); `make moon-check` is the same three with
  `moon check --deny-warn`, and `make check` runs both before the shell suites so a broken
  module fails first. The gateway's 40 tests live in `gateway/src/*_wbtest.mbt` (config,
  auth/tags, route, ledger, MCP), split out of `main.mbt` so the implementation file stays
  implementation.
  Formatting is gated: `make moon-fmt-check` runs in `make check` (and CI), scoped to
  first-party sources; generated `kernel/gen*`, vendored `kernel/async-core` and the
  `kernel/interface` / `kernel/world` bindings are excluded. The canonical form was applied
  in one migration commit, so the check is whitespace-only from now on.
  Public interfaces are gated too: the six first-party `pkg.generated.mbti` files are tracked,
  `make moon-info-check` runs in `make check` and fails when they drift from the sources, and
  `make moon-info-update` refreshes them after an intentional API change.

## Documentation

- Docs are indexed in README's **Documentation** table; a new `docs/*.md` page needs a row.
  (`docs/adr/` is exempt: the ADR row is enough.)
- ADRs live in `docs/adr/NNNN-slug.md` and carry `Status:` and `Date:` lines. They record a
  decision at a date: do not rewrite their history or update their numbers — add an update
  block or a new ADR.
- **Do not sprinkle counts.** The aggregate `make check` total is published in README,
  `docs/verification.md` and `EXPECTED_CHECKS` in `scripts/check-docs.sh` — bump them together.
  The MoonBit test total is its own number: it is published in README and `EXPECTED_MOON_TESTS`
  in the same script, and the prose carries a `%%MOON_TESTS%%` placeholder until it is measured
  (a leftover placeholder fails the docs check). Per-suite counts are not published in prose at
  all: the suites print their own `ok` lines, and a number in a paragraph rots faster than the
  total. The version in README must match `crates/host/Cargo.toml` and the component's version line;
  `check-docs.sh` fails otherwise.
- Run `sh scripts/check-docs.sh` (wired as `make docs-check`): relative links, page indexing,
  ADR headers, stale aggregate and MoonBit test counts (including a leftover
  `%%MOON_TESTS%%` placeholder). Fix the docs, don't weaken the check.
- Claims must be measurable: benchmark numbers come from `bench/`, and what is unsolved is
  stated in [docs/limitations.md](docs/limitations.md), not implied to be fixed.
