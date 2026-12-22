# AGENTS.md

Guidance for AI agents working here. This is a map, not the manual: every statement should
point at a file you can open. Limes v0.20.0, Apache-2.0 ([LICENSE](LICENSE), [NOTICE](NOTICE)).

## What this is

- **One human task, one session tree, one execution boundary.** `limes` runs one root session
  per process; several tasks are several deployments, never a scheduler. A task is the agent
  container/Pod plus an optional sandbox (`LIMES_SANDBOX=local|auto|opensandbox`, default
  `local`; local form `LIMES_LOCAL_SANDBOX=none|auto|bwrap`, default `none`). Remote backends
  are the `SandboxProvider` SPI (OpenSandbox mock-tested; real integration deferred); the
  **local sandbox** (`bwrap` + per-command user/PID namespaces) is the active runtime work.
  In-house **Wasm workloads are deferred** (ADR 0028,
  [docs/wasm-provider.md](docs/wasm-provider.md)); `sandboxd`/UDS was removed in v0.17 —
  `uds`/`tcp` are startup errors; local + provider are the only backends
  ([ADR 0009](docs/adr/0009-execution-sandbox-split.md)).
- **The agent loop lives in a MoonBit WebAssembly component** (`limes-agent.component.wasm`):
  loop, memory policy, time budget and mid-command policy over streaming commands are guest
  code; the host streams chunks and records facts. The **Rust host supplies only capabilities**
  (processes, disk, sockets) plus persistence/metering; the **provider key lives in a gateway
  sidecar** sharing only the agent's network namespace. Neither decides the task.
- **The console** is a MoonBit control plane on MoonBack 0.9.0 (`console/`): it serves the
  browser UI, reads session files and starts sessions through its launcher, owns the file store,
  the provider registry/credential files, and leases one provider to each session gateway. It
  **always runs in a container**
  ([ADR 0030](docs/adr/0030-containerized-console-and-socket-launcher.md)):
  `limes-console setup`/`start`/`down` (Linux) and `tools/limes-launcher up`/`down` (Windows)
  start `limes-console:dev`; single-host sessions go only through the socket launcher
  (`LIMES_LAUNCHER=socket`) or `LIMES_LAUNCHER=k8s`; the legacy host-CLI launcher is
  compatibility-only. [docs/local-first.md](docs/local-first.md).
- **Session file I/O, P0/P0.1/P1a/P1b/P2** (ADRs 0031/0034): sources (uploads, one Git repo
  or one saved Project), ephemeral work copy, `outputs/`/pinned/declared artifacts and P1a
  human files, patch export and person-initiated push; **P2 (v0.20.0)** ships the local-only
  host bridge behind **Open a folder…** and **Save to folder…**. There are **no host mounts and no live
  folder sync**; PR/`gh`, SSH remotes, force push, zip bundles, live checkouts, multi-repo/
  GitHub App flows, the MCP `record_artifact` call form/workspace-files capability and P3
  connectors remain future. K8s needs the shared/human claims (invariants below;
  [k8s/README.md](k8s/README.md)); [docs/local-first.md](docs/local-first.md#files-and-outputs).
- **Control-plane store: SQLite WAL `console.db`** (Phase 1,
  [ADR 0032](docs/adr/0032-sqlite-wal-control-plane-store.md)): launches, `request_id`
  idempotency, quota/retention inputs, audit and file-facts metadata in `<home>/console.db`
  (schema v4) via `console/db`; everything else stays files/secrets. Phase 2 (`session.db`,
  `usage.db`) and Phase 3 (Postgres) are pending; WAL needs local POSIX FS (one replica;
  single-node K8s in Phase 1).
- **Model-proposed tools** (Phase 1, v0.19.0; **Proposals** view v0.19.1; ADR 0033): a model
  proposes a `limes-forge` tool via `limes_control`/`tool.propose`; the console
  validates/materializes it, pure-compute tools auto-activate under policy, and capability
  requests wait for an operator grant in **Proposals** (or `/api/tool-proposals`). **No typed
  `tools` sixth import** (rejected, ADR 0029): the constrained `limes-mcp` bridge is the call
  path and the five imports stay final.
  [docs/mcp.md](docs/mcp.md#model-proposed-tools-adr-0033-phase-1).
- Read [README.md](README.md), then [docs/architecture.md](docs/architecture.md) for the four
  boundaries; [docs/development.md](docs/development.md) has the layout;
  [docs/limitations.md](docs/limitations.md) and [docs/roadmap.md](docs/roadmap.md) say what is
  not solved and what is next.

## Repository map

| path | what it is |
|---|---|
| `crates/` | the six Rust crates, one Cargo workspace (root `Cargo.toml`, `Cargo.lock`, `target/`): `host`, `session`, `mcp`, `audit`, `tool-contract`, `toolhost`; every cargo command runs from the root. Rust is the exception, not the default — see [Choosing a language](#choosing-a-language). |
| `crates/host/` | `limes`: Rust binary embedding wasmtime 51; serves the component's imports, persists sessions, calls the model, meters spend. CLI `main.rs`/`cli.rs`; capabilities `agent_host.rs`; tasks/sub-agents `tasks.rs`; executor seam + provider SPI `sandbox.rs`, OpenSandbox `sandbox_opensandbox.rs`, bubblewrap `bwrap.rs`. |
| `kernel/` | the MoonBit components: `loop/` the one loop (entry `agent/` = `minimal`; `harnesses/{plan,code,verify,research,code-moonbit}/`, plan supported, others experimental opt-in), `src/` protocol + prompt, `interface/` imports, `wit/` + `wit-agent/` contracts, `gen*/` committed wit-bindgen output, `async-core/` vendored async runtime (Apache-2.0 headers). |
| `gateway/` | credential gateway: MoonBit module (`gateway/src/main.mbt`, `preferred_target = "native"`) holding the key, forwarding HTTP, running no command, optionally masking/restoring secrets (`LIMES_GATEWAY_REDACT`, `redact.mbt`), appending only its usage ledger. Builds `limes-llm-gateway` (glibc; host + `just check`) and `...-musl` (Alpine); TLS dlopens `libssl.so.3`, so the image installs `libssl3` and the artifacts are not interchangeable. [gateway/README.md](gateway/README.md), [ADR 0003](docs/adr/0003-isolation-gateway.md). |
| `console/` | MoonBit console module (`preferred_target = "native"`, MoonBack 0.9.0 + `moonbitlang/x`), **six packages**: `src/` (executable, host `setup`/`start`/`down`, `serve`, CLI `cli.mbt`; **P2 host bridge** `bridge.mbt`, lifecycle `start.mbt`/`bootstrap.mbt`); `server/` (only MoonBack importer; `/api/projects`, `/export/patch`, `/push`, `/mcp`, `/api/tool-proposals`; streams uploads to `launcher`); `core/` (config incl. `LIMES_HOST_BRIDGE_URL`/`_TOKEN` validation/redaction, auth, audit, quota/retention); `launcher/` (socket launcher: Engine API, `kiri`/`docker`/`podman`, soft stop; legacy host-CLI; K8s Pods; `files.mbt`, P1a `human_files.mbt`, declared `artifact_manifest.mbt`, P1b `git.mbt` — clone, push, projects/`project.md` — `tools.mbt`); `db/` (sixth package, only SQLite caller via `moonbit-community/sqlite3@0.2.5` — SQLite 3.49.1, native+wasm, Apache-2.0; schema v1–v4 + migrations, legacy importer, launches/audit/file-facts/`human_files`/`projects`/Git/tool APIs); `tests/` (43-case black-box harness + golden store). [console/README.md](console/README.md), ADRs 0010/0030/0032. |
| `crates/session/` | `limes-session`: Rust session-directory reader for the CLI and `limes watch`; the console reads through `console/session`; both share the golden harness and fixtures. |
| `crates/mcp/`, `crates/audit/` | `limes-mcp` (JSON-RPC through the gateway, no credential); `limes-audit` (independent verifier of hash-chained ledgers/exec records). |
| `crates/tool-contract/`, `crates/toolhost/` | verifier side of the tool plane: manifest/digest/policy contract and the digest-verifying runner (`limes-toolhost`; `register` operator helper; shells to `moonrun`). Serves explicit manifests (`serve <manifest...>`) or a console-materialized directory (`serve --tools-dir <DIR>`, `/mcp/<name>`, hot reload; Phase 1 path) with no DB, compiler or key. Not in the runtime image; ships in `limes:code-moonbit` and `limes-toolhost:dev`; operator-run (ADRs 0017/0018/0029/0033). |
| `forge/` | builder side: `limes-forge` (MoonBit, native) builds a `.mbtx` via `moon`, digests source + Wasm, writes `dist/tool.manifest.json`, tests through toolhost. In `limes:code-moonbit`, not the runtime image; never holds a credential. ADR 0022 §3, ADR 0029. |
| `edge/` | optional MoonBit ASGI process: OpenAI/Anthropic, ACP, A2A, Agent Skills adapters over the console API; holds the console bearer token, no provider key/loop policy; not deployed by default (`just edge-test`). |
| `schemas/` | cross-language JSON Schemas: `session-capabilities.v1.json`, `tool-manifest.v1.json` (the schema, not a parser, is truth). `limes-forge` compiles the manifest schema in (`just schemas`, gated by `schemas-check`); the Rust verifier keeps its own parser; both pinned to `tests/fixtures/schemas/tool-manifest/`. [schemas/README.md](schemas/README.md). |
| `tools/limes-launcher/` | Windows host entry: starts `limes-console:dev` via Kiri's WSL Docker socket (`LIMES_LAUNCHER=socket`, `LIMES_LAUNCHER_PROFILE=kiri`; `up`/`down`/`status`); Linux counterpart `limes-console setup`/`start`/`down` ([docs/kiri-local.md](docs/kiri-local.md)). **P2 host bridge**: `lib/bridge.mjs` (same protocol; pure Node stdlib) + `lib/bridge-main.mjs` (`bridge` command, token env/state file, detached child/health, `up`/`down`), `<stateDir>/host-bridge.json` (`0600`, no token), PowerShell `FolderBrowserDialog` picker (injectable; `LIMES_HOST_BRIDGE_PICKER`), `test/bridge.test.mjs` + `entry`/`args`; [tools/limes-launcher/README.md](tools/limes-launcher/README.md). |
| `ui/` | browser UI (MoonBit + luna, one static ES module); operator **Proposals** view (`proposals.mbt`, v0.19.1; separate from read-only Tools panel) + js/wire tests. **P2** `ui/src/bridge.mbt` (wired in `main.mbt`/`files.mbt`): `GET /api/host` parsing, bridge client (CORS bearer token, never console token), **Open a folder…**/**Save to folder…** flows, fake-bridge jsdom tests. **CSS**: `index.html` is a **1,831 B** base/token layer only (11 selectors/39 declarations; no view selector, `@media`, keyframe); all views incl. P2 use the **Luna CSS Style API** in four modules (`styles.mbt` + shared/Proposals/`luna_styles()`/`luna_css()`/`install_luna_styles()`, `shell_styles.mbt`, `files_styles.mbt`, `bridge_styles.mbt`), **249** styles/**226** helpers, marker classes + atoms, `.when` variants, one `#luna-css` sheet; `moon.pkg` imports `mizchi/luna/x/css`; **84** js tests/**1,297** wire assertions; `build/ui/app.js` **1,423,796 B** at v0.20.0. [ui/README.md](ui/README.md). |
| `skills/`, `human/` | the read-only skill catalog; the one file a person writes (`inbox.jsonl`, read-only mount). |
| `k8s/` | Kustomize overlays (`magpie-in-cluster`, `magpie-external`) over `deploy/kustomization.yaml` (GHCR images, launcher base/style). `session-storage-single-node` adds PVs/PVCs (`limes-session-records`, `limes-usage-ledger`, `limes-human-channels`): file/repo sources take the session-records claim (`LIMES_LAUNCHER_STATE_PVC`; console `/state/workspaces` + `/state/ephemeral`; Pod `/work` = `workspaces/<session>`; single-node; repo seeds incl. `.git`); `console.db` (+`-wal`/`-shm`; v4) and snapshot blobs stay on the console's own `limes-console-state` PVC (WAL local POSIX FS); human bytes/`project.md` on the human claim; `human_files`/`projects`/Git rows in `console.db`; secrets out of band. Sources are off without the records claim; human-file attach/messages 501 without the human claim (project sessions start; `project.md` then doesn't reach the Pod). `tools/*` + MCP catalogs on `limes-console-state`; optional `deploy/toolhost-k8s.example.yaml` mounts it read-only for `--tools-dir`; `LIMES_TOOLHOST_URL`/`LIMES_TOOL_AUTO_GLOBAL`/`LIMES_TOOL_PROPOSALS`; Git token from Secret file/env (or `/config/git.token`), never manifest/DB/source. [k8s/README.md](k8s/README.md). |
| `deploy/` | manifests + `deploy/container/` images: `Containerfile` (runtime: Alpine + `libssl3` + static `limes`/`limes-mcp`/`limes-audit`, musl gateway, components; + `.toolbox`), `Containerfile.code-moonbit` (builder: Debian + MoonBit + forge/toolhost; glibc gateway), `Containerfile.toolhost` (toolhost + `moonrun`, no compiler/key; `limes-toolhost:dev`), `Containerfile.console` (console + `build/ui` + curl + `git`; kubectl unless `WITH_KUBECTL=0`), `Containerfile.console-image` (builder stage), `Containerfile.sandbox` (`limes-sandbox:dev`), `entry.sh`, hardened `run.sh`; `deploy/opensandbox/` profiles; `deploy/toolhost-k8s.example.yaml` (not in Kustomize base); `compose.sandbox.yaml` removed with `sandboxd`. |
| `tests/`, `bench/` | offline suites, mocks and fixtures: `harness_conformance.sh`, `local_sandbox_tests.sh` (bwrap), `tool_artifact_tests.sh`, `tool_loop_tests.sh`, `host_bridge_tests.sh` (P2 E2E, 382 checks; in `just check`), `crates/host/tests/provider_conformance.rs`; `console_container_tests.sh` (`just console-container-test`) is the **Docker/CI-only** console + socket-launcher smoke (not in `just check`; CI `packaging` + release `publish`; skips without Docker) covering ADR 0031 files and P2 `host_bridge`; benchmarks + `bench/harness-arms.sh`. |
| `scripts/` | `check_imports.sh`, `check-docs.sh` + `check-doc-anchors.py` (docs link/anchor/count gates), `check-deploy-state.sh`, `check-console-security.sh` (source gate: key naming, process spawn, write allow-list, MoonBack confinement), `check-names.sh`, `workspace-scan.sh`, `gen-abi-shim.sh`, `console-moon-smoke.sh`, `mooncc`/`mooncc-host`/`mooncc-musl`, `opensandbox-poc.sh`. |
| `docs/` | prose docs + `docs/adr/`; indexed by README's Documentation tables; release notes in `docs/releases/`. |
| `build/` | git-ignored output: `components/`, `fixtures/`, `gateway/` (both), `ui/`, `console/limes-console`, `forge/`, `toolhost/`. |
| `.github/workflows/` | `ci.yml` (main/PR/dispatch; parallel `test`, `ui`, `integration`, `packaging`) and `release.yml` (main, `v*` tags, dispatch; `verify`, `artifacts`, `integration`, `publish`; `publish` needs the first three). **Tags run only `release.yml`**; dev-only images, Kiri-slim and `just bindings` are main/PR CI only; release does not publish builder/toolhost images. Jobs/gates: [Tests](#tests). |

There is no `tui/`: the full-screen TUI was removed in v0.14; `limes watch` / `say` / `stop`
are the terminal door now.

## Choosing a language

**MoonBit is the default for new work.** A new process, library, adapter or component is
MoonBit unless it needs one of four named things, and the commit says which
([ADR 0022](docs/adr/0022-moonbit-first-language-policy.md)):

| exception | here | why Rust is the answer |
|---|---|---|
| the agent host | `crates/host` | wasmtime has no MoonBit binding, and the OS layer is exactly what the guest cannot have |
| an independent second implementation | `crates/audit` | one language would let one bug pass both sides of a hash chain |
| an existing sandbox CLI | `crates/mcp` | a 748 KB static binary in the agent image; a rewrite buys churn, not safety |
| the digest-verifying tool runner | `crates/toolhost` | counterpart of the MoonBit control plane's artifact metadata |

"The Rust host is next door" and "the author was already in that crate" are not exceptions.
Existing Rust is **not** ported for its language: a crate moves when it is reworked for another
reason. The reason is measured, not stylistic — on 2026-12-18 a one-file `crates/host` change
cost a **5m12s** release relink and a root `target/` of **11 GB**, against ~2 minutes and
**816 MB** of `_build/` for a MoonBit module on the same machine. The tool plane follows the
rule: `schemas/tool-manifest.v1.json` is the cross-language truth, `limes-forge` is MoonBit
(`forge/`), and `limes-toolhost` stays Rust while it is the verifier. The Wasm runtime family
is `wasmtime` (pinned 51.0.2), in two instantiations that must stay apart: embedded in the host
for the agent loop (five imports, async component model — not a sandbox) and separate for
tools (WASI-only via `moonrun`, own engine/linker at the tool boundary). Wasm **workloads** are
deferred to a mature open-source runtime (ADR 0028); when adopted they must keep the same
separation — own engine/linker, its own container, never the agent's linker. Wasm is not a
kernel boundary; see [docs/wasm-provider.md](docs/wasm-provider.md).

## Build and test

The justfile runs every recipe through `sh` (`set shell := ["sh", "-c"]`), so the usual
toolchain locations on PATH (MoonBit, `~/.cargo/bin`, `~/.local/bin`) resolve as in your shell.
`.github/workflows/ci.yml` pins `WASMTIME_VERSION: 51.0.2` (embedded wasmtime),
`WASM_TOOLS_VERSION: 1.264.0`, `WIT_BINDGEN_VERSION: 0.64.1`, `MOONBIT_VERSION:
1.0.0-rc2+ca74ebe6d` and `just` 1.59.0; `release.yml` pins wasm-tools/MoonBit to the same values.

**Every entry point is a recipe** ([ADR 0022](docs/adr/0022-moonbit-first-language-policy.md)
§4): run `just <recipe>` and document that, never `sh path/to/script.sh`. `just --list` is the
entry surface; `scripts/` and `tests/` are what a recipe calls. The justfile is the only file
that names `sh`; it still needs a POSIX `sh` on PATH (Git Bash on Windows) — the image and the
container entrypoint are the only places that invoke a script directly.

| command | does | needs |
|---|---|---|
| `just check` | all offline checks: MoonBit + shell + Rust suites, fmt/info/schemas checks, source gates (see [Tests](#tests)) | previous `just host`; moon, wasm-tools, cargo, python3, node, curl, openssl; bwrap |
| `just test` / `host` / `kernel` | shell suite only / build `limes` (kernel first) / six harness components + kernel fixture (`build/components/`, `build/fixtures/`) | host build / cargo / moon + wasm-tools |
| `just bindings` | regenerate `kernel/gen*` from the WIT + shim | wit-bindgen |
| `just moon-check` / `moon-test`; `moon-fmt`(+`-check`); `moon-info`(+`-check`/`-update`); `schemas`(+`-check`) | workspace check/test (six modules, per-module `preferred_target`); format; 18 tracked `.mbti` (`INTERFACES`); forge schema constants — checks in `just check` | moon (+ git), node + C toolchain; python3 |
| `just moon-console` / `moon-console-musl` (aliases `console`/`console-musl`); `console-check`/`console-dev`/`console-test` | console native/static binary; console-only checks/tests | moon + C toolchain / static link |
| `just moon-console-smoke` / `moon-console-golden` | loopback smoke / 43-case golden harness (`run.sh --record-golden`, ADR 0024) | moon, curl, sh / C toolchain, python3 ≥ 3.10 |
| `just session-test`, `mcp-test`, `audit-test`, `provider-test`, `journal-test` | one crate/provider/journal suite | cargo (+ moon for gateway) |
| `just forge`, `forge-static`, `toolhost`, `toolhost-musl`, `image-toolhost`, `image-code-moonbit` | forge/toolhost binaries + builder/toolhost images | moon/C; cargo/musl; podman + network |
| `just tool-test`, `tool-loop-test`, `bridge-test` | tool artifact suite / closed-loop E2E / P2 bridge E2E (`tests/host_bridge_tests.sh`; both E2Es in `just check`) | gateway, mcp, console-dev, forge, toolhost, moon/moonrun; bridge also curl, python3 |
| `just ui` / `ui-check` / `ui-test` | build / type-check UI bundle; jsdom wire test | moon (JS), node + jsdom |
| `just gateway` / `gateway-musl`; `gateway-tls-test`, `gateway-test`, `gateway-ledger-test` | glibc/musl gateway builds; HTTPS smoke; gateway + ledger suites (TLS + ledger in `just check`) | moon + toolchain; python3, openssl, curl |
| `just host-musl`, `mcp-musl`, `audit-musl`; `image`, `image-toolbox`, `run-hardened` | static Linux binaries; Alpine / jj image; hardened container pair | rustup musl + musl-gcc; podman + all musl builds |
| `just console-image`, `console-image-kiri`, `console-images`; `console-container-test` | console images from one static build (full adds kubectl; Kiri-slim omits); Docker smoke (`CONSOLE_BIN`/`CONSOLE_IMAGE`/`SESSION_IMAGE`; not in `just check`) | podman, `moon-console-musl`, `ui`; Docker daemon |
| `just host-agent`, `smoke-model` | one real session / one real-endpoint task (skips without key) | host build (+ key) / `LIMES_API_KEY` + `LIMES_MODEL` |
| `just edge-test`, `deploy-test`, `docs-check`, `check-imports`, `workspace-scan <dir>`, `opensandbox-poc` | edge suite / deploy parity / docs links+anchors+index+counts checks / five-import+zero-WASI gate / secret scan / OpenSandbox PoC | respective builds; docs+deploy in `just check`; PoC needs a runtime |

`just check` and the crate test targets are offline and key-free. The console's loopback smoke
and golden contract harness are not inside `just check`; CI and release run
`just moon-console-smoke` and `just moon-console-golden` (`console/tests/run.sh --golden`).
To run a session offline, use a scripted model:
`LIMES_MOCK=/tmp/mock.txt LIMES_AGENT_COMPONENT=$PWD/build/components/limes-agent.component.wasm limes run "..."`.

## Changing the WIT contract

The contract is `kernel/wit-agent/world.wit` (`kernel/wit/world.wit` for the pure kernel
fixture). Change it in this order:

1. edit the WIT;
2. `just bindings` — wit-bindgen regenerates `kernel/gen*`, then `scripts/gen-abi-shim.sh`
   re-applies the hand-written shims; `just kernel` builds the components. Output ordering is
   not stable between runs, so reorder-only churn in `kernel/gen*` is expected: validate, do
   not chase the diff;
3. update the guest (`kernel/agent/agent.mbt`, `kernel/src/`);
4. implement the host side in `crates/host/src/`;
5. extend the tests (`tests/host_tests.sh`, crate test modules) and run `just check`;
6. update the docs (`docs/architecture.md`, `docs/development.md`, README, and this map) and,
   if the shape changed, add an ADR update rather than rewriting an old ADR.

`just check-imports` is the gate: the shipped agent component must import **exactly the five
typed capabilities** — `work` (execution, including pattern/hang stops and streaming commands,
and background tasks), `control`, `memory`, `llm`, `state` (operator bounds and the meter) —
and **zero WASI**. The expected list lives in that script. Adding an import is a security
decision, not plumbing: the list and the docs change together, deliberately. Streaming was
added inside `work` (`execute-stream`) without a sixth import. **There is no typed `tools`
import and none is planned:** it was rejected as not a clean design
([ADR 0029](docs/adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)); the
constrained `limes-mcp` bridge is the call path and the five imports are final. Do not add a
`tools` interface to the WIT.

The contract is versioned: `kernel/wit-agent/world.wit` is `package limes:agent@0.3.0`. A change
that moves or removes a method is a version bump, and every prebuilt harness component must be
rebuilt against the new world. `0.3.0` added `execute-until`'s pattern list + hang window and
`execute-stream` with `exec-event` (five imports, `exec-result` unchanged); a component built
for `0.2.0` cannot be loaded by a `0.3.0` host, and `0.1.0` was already refused by `0.2.0`.
The streaming change is [ADR 0027](docs/adr/0027-streaming-observations-implemented.md).

## Hard invariants — never break these

- **Five typed imports, no WASI in every agent component.** The deployment rests on the guest
  being unable to spawn processes, open sockets or read the key. A harness is a policy over
  the same loop, never an extra capability: `crates/host/` loads `LIMES_HARNESSES` components with
  the same linker, and `work.spawn(kind=agent)` must name one of them.
- **No typed `tools` import; the constrained `limes-mcp` bridge is the call path.** The sixth
  import was rejected as not a clean design ([ADR 0029](docs/adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)).
  Tool-first sessions (`shell: false`) permit only a `limes-mcp` invocation and reject
  metacharacters, arbitrary binaries and background shell work. Tool artifacts are served by
  the operator-managed `limes-toolhost` and registered through the console's MCP registry;
  the builder image (`limes:code-moonbit`) and `forge` grant (`LIMES_ALLOW_FORGE`, best-effort)
  are the build side. A model can now propose a tool explicitly through the console's
  `limes_control` MCP server (`tool.propose`, ADR 0033); this stays inside the same
  `limes-mcp` bridge, adds no import and never flips tool-first into a shell. Do not add a
  `tools` WIT interface or host MCP protocol implementation.
- **Model-proposed tools: explicit proposal, capability grants, and an operator-provisioned
  DB-free toolhost.** The model decides what to propose; the environment validates and the
  operator grants/denies capabilities (pure-compute tools auto-activate only under explicit
  operator policy — `session` scope by default, `LIMES_TOOL_AUTO_GLOBAL=1` allows `shared`).
  No auto-capture, capability-gap counter or implicit `reusable` flag; Phase 1 has no
  auto-deopt, executor routing, workspace tools, partial capability narrowing,
  `value_ref`/secret broker, multi-node or marketplace. The console remains the only
  `console.db` writer (schema v4:
  `tools`/`tool_builds`/`capability_grants`/append-only `control_events`); the toolhost reads
  the materialized `<home>/tools/active` directory (`serve --tools-dir`) and never touches the
  DB. `limes_control` and `limes_tool_*` are reserved; `x-limes-session-id` is sent only for
  the `limes_control` lease. The operator pre-provisions the toolhost once; unset
  `LIMES_TOOLHOST_URL` leaves active DB tools unserved (`served:false`);
  `LIMES_TOOL_PROPOSALS` (default on) gates `limes_control`; per-session catalogs live at
  `<home>/mcp/catalogs/<session>.json`; the manual `register`/registry path remains for
  external MCP servers. The operator **Proposals** view (v0.19.1) is a facts-and-capability UI
  over the same API (grant/reject/revoke only; no ranking, recommendation, auto-grant or
  automatic selection/injection); the operator grants capability, not whether an abstraction
  is worth keeping. See [ADR 0033](docs/adr/0033-model-proposed-tool-sedimentation.md).
- **One root session per process; one human task is one agent boundary plus an optional
  sandbox.** No scheduler, no session multiplexer, no global budget shared across processes.
  Parallelism inside a task is the model's business. The invariant is that one host process
  owns one session directory and one root session — not that everything lives in one
  container: `local` (Tier 0) is one container, a deployment may add a sandbox
  container/Pod (`LIMES_SANDBOX=opensandbox`) or run the lightweight bwrap form, and a task
  never spans two hosts. Remote backends implement the `SandboxProvider` SPI; `LIMES_SANDBOX`
  accepts `local`, `auto` or `opensandbox` and anything else (including the removed `uds`) is
  a startup error.
- **The model owns `memory/transcript.json`** (the old `<session>/transcript.json` is a
  symlink kept for older readers). The host reads it fresh and writes back exactly what
  `memory.write` was given (atomic rename); it never re-serialises its own copy over the model's
  edits. It is memory, not evidence.
- **The provider key never enters the agent container.** It lives in the gateway sidecar, which
  runs no command and makes no decision.
- **Provider credentials: the console is the source and lease authority; the gateway holds
  only a memory lease; the agent never gets the key.** The console owns the provider registry
  (`LIMES_PROVIDER_CONFIG_FILE`), credential files (`LIMES_PROVIDER_SECRETS_DIR`) and the local
  `provider.key`; `console/core/provider.mbt` reads a credential only to answer the
  authenticated internal `POST /internal/provider/lease` (`console/server/mcp_internal.mbt`),
  which returns one provider's base URL, style and key to that session's gateway. A lease-mode
  gateway (`LIMES_PROVIDER_LEASE=1`) starts without a provider key and keeps the leased key in
  memory; the legacy `LIMES_API_KEY`/`LIMES_GATEWAY_KEY_FILE` path hands the key to the gateway
  directly for deployments that do not use console leasing. No key is written to `config.json`,
  `console.db`, audit, logs, argv, the agent env or session records. Only `console/launcher`,
  `console/src`, `console/core/provider.mbt` and `console/server/mcp_internal.mbt` may name a
  provider key; only `console/launcher` and `console/src` spawn a process
  (`console/session`/`console/db` name no key and spawn nothing). `scripts/check-console-security.sh`
  is the source gate in `just check`. `setup` writes `provider.key` (0600) in the config dir outside
  `$LIMES_HOME` (0700 config dir); a launched agent gets the home read-only, never the key
  directory. P1b's **Git token** is a separate console-side secret
  (`LIMES_GIT_TOKEN`/`LIMES_GIT_TOKEN_FILE`/config-dir `git.token`): only
  `console/launcher/git.mbt` reads it, only into the `git` child env — never
  argv/logs/DB/sources/launch records/gateway/agent env, with redacted errors;
  `LIMES_GIT_TOKEN[_FILE]` is filtered from every session child env
  (`LIMES_GIT_USERNAME` defaults to `x-access-token`). The console token is
  generated at `start`, printed once and never persisted. **Kiri is root-equivalent**, but its
  profile passes `--user <LIMES_LAUNCHER_USER>` (verified on Kiri 0.3.3 with `1000:1000` and
  `0:0`; default stays `1000:1000`); its agents are downweighted, not trusted. A local launch
  creates the console's usage-ledger directory and mounts it read-write at `/audit` in the
  **gateway** container only (never the agent), with `LIMES_AUDIT_FILE=/audit/<basename>` on
  the gateway. On the containerized local path `start` fixes the console's
  `LIMES_AUDIT_FILE=/state/audit/usage.jsonl` (a host `LIMES_AUDIT_FILE` is ignored, keeping
  the ledger under the state root); a hand-run `serve`, legacy host-CLI launch or K8s honours
  its env's `LIMES_AUDIT_FILE`. Inside `LIMES_HOME` only `<home>/audit` and its subdirectories
  are allowed; the home itself, its ancestors and every other in-home location (`sessions`,
  `ephemeral`, `human`, `workspaces`, `audit2`, ...) are refused, while a directory outside
  the home is allowed. K8s keeps its own `/audit` volume. A root bootstrap on Linux runs the
  console container as `0:0` and chowns `sessions/<id>` and `ephemeral/<id>` to
  `LIMES_LAUNCHER_USER`, and the audit directory plus an existing regular ledger to image user
  `1000:1000`; a non-root bootstrap runs it as host `uid:gid` with the socket group and does no
  chown; a failed chown fails the start before any container runs.
- **The console server always runs in a container; single-host sessions go only through the
  socket launcher.** One image, `limes-console:dev` (`limes-console-kiri:dev` is an optional
  no-`kubectl` slim build), runs as the K8s Deployment (`LIMES_LAUNCHER=k8s`) and as the
  local console container (`LIMES_LAUNCHER=socket`, alias `kiri-socket`;
  `LIMES_LAUNCHER_PROFILE=kiri|docker|podman`). The console and every session's agent +
  gateway containers share `limes-console-net` (console alias `limes-console`); the gateway
  reaches the console at `http://limes-console:18991`; the operator-run toolhost is a
  container on that network (`http://limes-toolhost:19876/mcp`). `LIMES_LAUNCHER_HOST_HOME`
  is the daemon-visible state root and only workspaces under it are accepted. Soft stop for
  a socket session is Engine API `kill?signal=SIGUSR1` to the agent container (`limes` is
  PID 1); K8s stays 501; the legacy host-CLI `local` backend keeps `host.pid` + `SIGUSR1`.
  The host entry (`limes-console setup`/`start`/`down` on Linux, `tools/limes-launcher` on
  Windows) only bootstraps the container and never serves the console. The legacy
  host-CLI launcher and host-run `serve` stay for compatibility and tests, not as a
  deployment shape. The console container is root-equivalent through the mounted socket and
  its token is in the container environment; there is no TLS in the console process.
- **The console is single-operator.** One shared bearer token (`LIMES_CONSOLE_TOKEN`)
  authenticates every `/api/*` request (except the public `/api/health` probe);
  `LIMES_CONSOLE_TOKEN_USER` (default `operator`) labels the operator on owner and audit
  fields. There are no per-user identities, alternate authentication modes, or
  administrator-only endpoints; owner fields are attribution, not access control, and every
  session under the console's home is visible to the token holder. Quotas
  (`LIMES_MAX_SESSIONS_PER_OWNER`, `LIMES_MAX_SPEND_USD_PER_OWNER`) apply to that operator,
  and retention report/prune are available to the token holder.
- **Session files: the store lives in `console/launcher`; `console/server` writes no files; its only DB writes are project rows (`/api/projects`) and tool/build/grant/control-event rows (`/api/tool-proposals` and `/mcp`) through `console/db`; host file facts are host-owned; no host mounts.** Uploaded sources are staged under `<home>/uploads/` and materialized read-only under `workspaces/<session>/sources/` before launch; the session works in an ephemeral copy. Upload staging, source materialization, seed writes, snapshot blobs, repo clones, `project.md`, push staging and file-store helpers are written only by `console/launcher/files.mbt`, `human_files.mbt`, `artifact_manifest.mbt` and `git.mbt` under the state root; launch/audit/file-fact/human-file **metadata** rows only by `console/db`. `console/server` streams upload bytes in and reads everything else out; its tool-plane artifact writes go through `console/launcher/tools.mbt` and its DB rows through `console/db`; no extra write allow-list exception and no *guest* import. **Host file facts** = `file_sessions`/`sources`/`artifacts` rows in `console.db` plus snapshot blobs under `<home>/files/<session>/artifacts/`, outside the agent-writable `sessions/<session>/` record: on the local socket path the agent's `/state` bind is read-only (it can read them, not modify them); on K8s both are on the console's own `/state` PVC, not the shared claim, so the Pod does not see them. **Human files** (P1a) are a separate data class: `human_files` rows in `console.db` and bytes at `<home>/human/<session>/files/<relpath>` on the human channel (dirs `0755`, files `0644` so an agent running as a different uid under the root bootstrap can read them; read-only `/human/files/<relpath>` in the agent; K8s human claim `limes-human-channels`; not private/secret), written only by the console's attach for a running session — no overwrite/delete, no auto message, never a source. **Declared artifacts** come from the model-written optional `outputs/artifacts.json` manifest (model-authored input, tolerant parse, malformed entries skipped and the manifest itself never an artifact; snapshot rows/bytes host-owned); `record_artifact` is a manifest, not an MCP tool or capability. **P1b repository sources** clone one repo into the seed root (`workspaces/<session>/` incl. `.git`; `.git` copied to the work copy and excluded from `workspace.diff`) and save one `sources` Git row (`url`/`ref`/40-hex `commit`) with `file_sessions.mode="repo"` (`git` is a console-image control-plane dependency, never in the agent/toolhost; clone/push run in `console/launcher/git.mbt`); **Projects** are operator-authored `projects` rows and `project.md` on the human channel (not prompt-injected, not a DB blob); export is the `workspace.diff` attachment, and push is a person action (`HEAD:refs/heads/<branch>`, default `limes/<session>`, no force) from the ephemeral work copy — never the seed, diff or source row. No SSH, PR/`gh`, force push, zip bundle or live project checkout in P1b. Session records remain model-writable as before (the existing `meta.json`/`exec.jsonl` caveat). File sessions require `allow_shell: true`, granted by **explicit consent** (the person ticks **Run commands**; attaching files never ticks it and Create is blocked until they do; the API still refuses tool-first + sources), and the launcher grant is `fsRead: true`, `fsWrite = allow_shell`; sources are fixed at creation and never injected into the model's prompt (Freehand — the agent reads them only through `work.execute`). Preview policy is safe by construction: UTF-8 text as `text/plain; charset=utf-8` and raster images only; HTML/SVG as source text; everything else download-only with `Content-Disposition: attachment` and `nosniff`; no token in URLs, no symlink following, normalized workspace-relative paths. K8s file sources need the shared claim (`LIMES_LAUNCHER_STATE_PVC`; console `/state/workspaces` + `/state/ephemeral`; Pod `/work` from `workspaces/<session>`), and `GET /api/host` reports `{"files": <bool>, "host_bridge": null}` on K8s/remote — no host mounts and no live sync. Retention prunes only `ephemeral/`; `DELETE` keeps the files (including human files and repo seeds) and DB rows; the eleven audit actions are launch/stop/message/attach/artifact_pin/artifact_download/`human_file`/`git_push`/`project_create`/`project_update`/`project_delete` ([ADR 0031](docs/adr/0031-session-file-io-sources-workspace-artifacts.md)).
- **Local host bridge (P2): local-only, person-picked, browser-orchestrated; the console stays read-only/no-spawn and never learns a host path.** ([ADR 0034](docs/adr/0034-local-host-bridge.md).) The bridge is a loopback HTTP service started by the **local host entry only** (`limes-console start`/`down` on Linux, `tools/limes-launcher up`/`down` on Windows; `bridge` is the host-owned subcommand/child); K8s, remote consoles and `serve` without bridge env report `host_bridge: null`, and there is no K8s bridge manifest/Service/volume/new env. The bridge token/URL reach the console container only as `LIMES_HOST_BRIDGE_URL`/`_TOKEN` and are exposed only by authenticated `GET /api/host` as `host_bridge: {"url","token"}` — never in `/api/health`, `/api/tools`, errors, audit, DB rows, launch records, session env, URLs or logs; `console/server`/`core`/`session`/`db` never import an HTTP client for the bridge and never spawn it. **The browser calls the bridge directly**; the bridge never accepts a path from the browser (`POST /grants` refuses `path`/`root`/`folder`): **only the host-owned native picker** creates an opaque grant (Linux `zenity`/`kdialog` or `--picker`/`LIMES_HOST_BRIDGE_PICKER`; Windows PowerShell `FolderBrowserDialog`; `503` no picker, `409` one at a time). Snapshot walk skips VCS/build dirs and **secret patterns with no override**, never follows symlinks, lists skipped entries and enforces `LIMES_HOST_BRIDGE_MAX_FILES`/`_MAX_BYTES`/`_MAX_FILE_BYTES` (200 / 128 MiB / 32 MiB; `413` before a grant); manifest reads re-verify size/SHA-256 (`409` when changed since snapshot). Save-to-folder `plan`s, requires explicit confirmation for overwrites and changed-since-snapshot (a bridge-session snapshot-root fact only), preserves relative paths and refuses symlink/traversal targets. **Grants are in memory (max 64, oldest evicted); no folder path, grant or token enters `console.db`, audit or logs; `<home>/host-bridge.json` (`0600`) holds only `{pid,url,origins,started_at}`.** `console.db` stays schema v4 and there is no new audit action: snapshot uploads use the existing `attach` audit on create, artifact downloads use `artifact_download`, and bridge export writes are host-side and **not** console audit rows. Freehand: the host picker and local folder snapshot are a **person** action; no model tool, prompt, policy, auto-upload/auto-export/auto-overwrite or model-visible folder path/skipped secret/destination; **no host mounts, no live sync, no mid-session source change, no arbitrary path, no secret-include override, no Git via bridge, no zip, no persisted grants, no Windows CI picker test** ([limitations](docs/limitations.md#local-host-bridge-p2)).
- **Control-plane DB: SQLite WAL `console.db` is host-owned, single-replica, and local-FS only (ADR 0032 Phase 1).** Launches, `request_id` idempotency, quota/retention inputs, console audit and file-facts/human-file metadata live in `<home>/console.db` (`launches`/`console_audit` append-only triggers; `file_sessions` (`files`/`empty`/`repo`), `sources` (uploads or one Git row with `url`/`ref`/`commit`), `human_files`, `artifacts`, `projects`, and tool sedimentation's `tools`, `tool_builds`, `capability_grants`, `control_events` (append-only; separate from the eleven `console_audit` actions); `meta`; `user_version=4`; `artifacts.from` ∈ `outputs`/`pinned`/`declared`). `console/db` is the only package that calls SQLite, through `moonbit-community/sqlite3@0.2.5` (SQLite 3.49.1, native+wasm, Apache-2.0; transitive `moonbitlang/async`, declared 0.22.7 and resolved 0.22.11); the only DB writers are `console/db` (plus its one-time legacy importer), `console/launcher`/`console/core` (which call it), and `console/server` through `console/db` for project rows (`/api/projects`) and tool/build/grant/control-event rows (`/mcp`, `/api/tool-proposals`); the server writes no files (tool artifact files are written by `console/launcher/tools.mbt`); the toolhost never reads or writes `console.db`; with the community client there is no vendored SQLite C source to exclude, and `console/db/*` is still allow-listed for the `.imported` renames. The DB is `0600` under `<home>`, host-owned/outside the agent, and on K8s on the console's own `/state` PVC (not the shared claim). WAL must be verified on open with a clear error (no fallback); `synchronous=FULL`, `foreign_keys=ON`, `busy_timeout=5000`, `wal_autocheckpoint=1000`; no NFS/SMB/RWX; Windows/Kiri state root on a WSL ext4/Kiri volume (not DrvFs). One console replica; K8s single-node in Phase 1 (multi-node/HA is Phase 3 Postgres). A v1/v2/v3 DB migrates to v4 on open inside one `BEGIN IMMEDIATE` transaction with rows preserved (v2 adds `human_files`/`artifacts.from='declared'`; v3 adds Git columns, `mode='repo'` and `projects`; v4 adds `tools`, `tool_builds`, `capability_grants` and `control_events`); a fresh DB ends at v4; an older console refuses a newer DB (no downgrade), so keep a pre-upgrade backup if the old binary may be needed. Legacy `launches.jsonl`, `console-audit.jsonl` and `files/<session>/{sources,artifacts}.json` are imported once and renamed `.imported`; new sessions never write them, and the importer still imports only `outputs`/`pinned` rows. Session records, `audit/usage.jsonl`, transcript, the human channel (`inbox.jsonl`, human files, `project.md`), repo seeds (`.git`), pushed remote branches, MCP registry/catalogs, config/keys (`git.token`) and tool artifact bytes under `<home>/tools/` stay files; tool/build/grant/control-event rows are in the DB (v4); `human_files` rows and human-channel bytes must be backed up/restored together, `projects`/Git rows and tool records are in the DB, and `git.token`/remote branches are separate; `session.db`/`usage.db` are Phase 2 and Postgres is Phase 3 ([ADR 0032](docs/adr/0032-sqlite-wal-control-plane-store.md)).
- **Spend evidence is the gateway's hash-chained `usage.jsonl`**, outside the sandbox's reach.
  `meta.json` is a display convenience; the transcript is the model's draft.
- **The host decides nothing about the task.** No per-command approval, fixed timeout or policy
  in the gateway; refusals belong in the environment (no credential, no route, a throwaway
  workspace). A host-side compactor that rewrites the model's memory is a bug.
- **The exec record (`exec.jsonl`) is the host's word, not proof against a hostile model.**
- **Freehand: the model decides the task; the environment supplies facts and bounds.** No
  planner, compactor, per-command approval, hidden prompt policy, automatic capture of model
  behaviour (for example "this command worked, make it a tool"), or auto-curated
  source/tool choice. Host records are host-owned facts; model-visible feedback (errors,
  limits, capability denials, validation results) is fact, not task policy. Every new
  capability, route, UI control, tool-plane change or ADR carries a **Freehand check** in
  its design/PR: what stays with the model, what the environment enforces, what is a fact
  versus policy, and what the model can see; a proposal that cannot state this is not
  ready. The durable file-I/O rules are in
  [ADR 0031](docs/adr/0031-session-file-io-sources-workspace-artifacts.md#freehand-check).

## Tests

- **Suites and conventions.** Shell suites are `tests/<area>_tests.sh`, run through `just`
  (`just check` runs them; never `sh tests/x.sh`), use `ok`/`bad`/`check`, count failures and
  exit non-zero; `tests/tmp.sh`/`tests/ports.sh` give temp dirs/free ports. A new suite must be
  wired into the `check` recipe in the justfile (the lead owns it — ask, don't edit it).
  Everything is offline and deterministic (`LIMES_MOCK`, `tests/mock_*.py`, fixtures from
  `just kernel`); `just smoke-model` is the only real-key path — never make a test require one.
- **Gates and placement.** `just check` = MoonBit check/tests + fmt/info/schemas checks;
  offline shell suites (deploy, bwrap, gateway TLS, tool-loop, bridge, …); Rust crate/unit
  tests; `check-imports`, `check-console-security`, `check-names`, `check-docs`,
  `check-deploy-state`. **Not in `just check`:** `moon-console-smoke` + `moon-console-golden`
  (43-case candidate-only golden harness; CI `test` + release `verify`; new cases via `run.sh
  --record-golden`, ADR 0024; stays 43), `ui-test` (jsdom wire; CI `ui` + release `artifacts`),
  `edge-test` and Node launcher `node --test tools/limes-launcher/test/*.test.mjs` (CI `test` +
  release `integration`), `console-container-test` (Docker/CI-only; CI `packaging` + release
  `publish`; `REQUIRE=1`; skips without Docker; `tests/console_container_tests.sh` covers the
  containerized console, ADR 0031 files and P2 `host_bridge`; `:dev`/`:release`),
  `opensandbox-poc`. `moon-console-smoke` checks fail-closed startup, port 0, auth-before-404,
  static/traversal, 64 KiB body and SIGTERM drain.
- **CI/release job map** ([docs/development.md](docs/development.md#ci-and-release-workflows),
  [docs/verification.md](docs/verification.md)). **Tags run only `release.yml`.** `ci.yml`
  (main/PR/dispatch): `test` (build, `just bindings`, MoonBit checks/tests, console smoke +
  golden, full `just check`, edge, Node launcher, `check-imports`); `ui` (`ui-check`, `ui`,
  `ui-test`); `integration` (`just kernel`, `cargo test --release -p limes --test concurrency`,
  `--test provider_conformance`, `shared-key: test`); `packaging` (toolhost/builder image
  smokes, `limes:dev` + both console images via `just console-images`, Kiri-slim/full checks,
  `just console-container-test`). `release.yml` (main, `v*` tags, dispatch; `push` input):
  `verify` (full `just check` + bwrap, console smoke + golden), `artifacts` (Rust musl +
  MoonBit chain incl. static console + UI, `just ui-test`, uploads `image-artifacts`),
  `integration` (Rust concurrency/provider, edge, Node launcher), `publish` (`needs` first
  three; rebuilds `:release` images, smokes + `console-container-test`, pushes/attests).
  Nothing publishes until the first three pass. Main pushes publish `edge`/`sha-*`; `v*` tags
  publish version/major.minor/latest/sha (`latest`/major.minor only for stable tags). Dev-only
  images, Kiri-slim and `just bindings` are main/PR CI only; a tag relies on main CI at the same
  commit. Branch/tag-protection contexts change (`ci` no longer runs on tags). Dispatch:
  `gh workflow run ci.yml --ref <branch>`, `gh workflow run release.yml --ref <branch> -f
  push=false`, `gh run list`/`gh run watch`.
- **Coverage** ([docs/verification.md](docs/verification.md) has per-suite detail; suites
  print their own counts). Shell/Rust/MoonBit suites cover loop/ABI/stops/streaming, host tasks,
  harnesses, capabilities, CLI/HTTP/model, hygiene, deploy, bwrap, gateway ledger/TLS, tool
  loop, bridge, readers and the console contract. Tool plane:
  `tests/tool_artifact_tests.sh` (`just tool-test`) + `tests/tool_loop_tests.sh` (`just
  tool-loop-test`, in `just check`; manual + Phase 1 model-proposed flow); toolhost/console/
  gateway tests cover `--tools-dir`, `/mcp`, `/api/tool-proposals`, catalogs, reserved names
  and `session_header`. UI/CSS: js + `ui/test/wire.test.mjs` cover **Proposals** and the Luna
  CSS migration (base 1,831 B; one `#luna-css`; atoms per view, marker+atom classes, one sheet
  across view switching, no runtime-injected legacy style, P2 panels) — **84** js tests /
  **1,297** wire assertions. P2: `console/src` (17 new; 72→89) covers bridge
  protocol/picker/walk/limits/grants/plan/write/`start`/`down`; `console/core` (67) env/token/
  redaction; `console/server` (67) `GET /api/host`; console total **436** (src 89, server 67,
  core 67, launcher 132, session 41, db 40); Node **114** tests; `tests/host_bridge_tests.sh`
  (`just bridge-test`, **382** checks) drives the Linux bridge with `LIMES_HOST_BRIDGE_PICKER`;
  container smoke covers the lifecycle and `null`; no Windows CI runner. Files/DB: packages +
  container smoke cover store, host-owned layout, P1a human files, declared manifest, shell
  consent, P1b Git/Projects/patch/push, eleven audit actions, schema v1–v4, WAL, migrations,
  legacy import and DB-backed golden/rollback; golden stays 43. Limits/routes:
  [docs/local-first.md](docs/local-first.md#files-and-outputs).
- **Two readers and MoonBit gates.** `crates/session` and `console/session` both assert
  `tests/fixtures/sessions/` (one dir per case + golden record), so drift fails `just check`;
  regenerate goldens only after deciding which reader is right (ADR 0023). MoonBit tests live
  in `*_test.mbt`/`*_wbtest.mbt`; the six modules declare `preferred_target` (`kernel` wasm,
  `gateway` native, `ui` js, `console` native with six packages, `edge` native optional,
  `forge` native); root `moon.work` names all six, so one `moon test` runs every backend.
  `just check` runs moon-check/test first. A fresh checkout needs network once for UI pre-1.0
  deps + a C toolchain for the gateway; gateway has 54 tests in `gateway/src/*_wbtest.mbt`;
  `gateway/tests/tls_smoke.sh` catches the TLS dlopen mismatch. Console package tests run in
  `just moon-test`/`console-test`; outer contract is the 43-case harness
  (`console/tests/README.md`), smoke and source gate; socket-launcher tests cover Engine-API
  argv, profiles, SIGUSR1 and bootstrap rules. `moon-fmt-check` gates formatting (excluded:
  `kernel/gen*`, `kernel/async-core`, `kernel/interface`, `kernel/world`); 18 tracked
  `pkg.generated.mbti` files are gated by `moon-info-check`, refreshed with `moon-info-update`;
  `just ui-test` runs in CI `ui` + release `artifacts`, not `just check`.

## Documentation

- Docs are indexed in README's **Documentation** tables (one compact map, grouped); a new
  `docs/*.md` page needs a row there (`docs/adr/` is exempt: the ADR row is enough). Release
  notes live in `docs/releases/vX.Y.Z.md`; current is [v0.20.0](docs/releases/v0.20.0.md),
  earlier notes in `docs/releases/` (v0.18.0–v0.19.3), linked from README and
  [docs/roadmap.md](docs/roadmap.md).
- **Canonical docs**: [docs/local-first.md](docs/local-first.md) (operator guide:
  setup/start/down, `serve`, config/key, socket, mounts, limits;
  [files/outputs](docs/local-first.md#files-and-outputs);
  [P2 host bridge](docs/local-first.md#the-local-host-bridge-p2-open-a-folder--save-to-folder);
  [SQLite](docs/local-first.md#console-state-store-sqlite-wal));
  [docs/operations.md](docs/operations.md) is day-2 operation (state layout,
  [files/outputs](docs/operations.md#session-files-and-outputs),
  [host bridge](docs/operations.md#local-host-bridge),
  [SQLite](docs/operations.md#console-state-store-sqlite-wal),
  [tool loop](docs/operations.md#the-wasm-tool-loop-build-serve-register-call), env);
  [docs/architecture.md](docs/architecture.md) has the four boundaries, write ownership and
  trust domains; [docs/mcp.md](docs/mcp.md) the tool loop and
  [model-proposed tools](docs/mcp.md#model-proposed-tools-adr-0033-phase-1);
  [docs/verification.md](docs/verification.md) suite coverage; [docs/development.md](docs/development.md)
  build loop, layout, UI/CSS and [CI/release](docs/development.md#ci-and-release-workflows);
  [docs/limitations.md](docs/limitations.md) what is unsolved (incl.
  [P2 limits](docs/limitations.md#local-host-bridge-p2)); [docs/roadmap.md](docs/roadmap.md)
  what is next and refused. Pieces: [k8s/README.md](k8s/README.md) (claims, mounts,
  backup, toolhost), [tools/limes-launcher/README.md](tools/limes-launcher/README.md) (Windows
  P2 bridge, state file, picker, limit gap), [console/README.md](console/README.md),
  [console/tests/README.md](console/tests/README.md), [console/src/cli.mbt](console/src/cli.mbt),
  [gateway/README.md](gateway/README.md), [ui/README.md](ui/README.md).
- **ADRs** live in `docs/adr/NNNN-slug.md`, carry `Status:` and `Date:` lines, and record a
  decision at a date: do not rewrite their history or renumber them — add an update block or a
  new ADR. Key ones: [0010](docs/adr/0010-moonbit-console.md),
  [0011](docs/adr/0011-single-operator-console.md),
  [0012](docs/adr/0012-kiri-socket-first.md),
  [0030](docs/adr/0030-containerized-console-and-socket-launcher.md),
  [0031](docs/adr/0031-session-file-io-sources-workspace-artifacts.md),
  [0032](docs/adr/0032-sqlite-wal-control-plane-store.md),
  [0033](docs/adr/0033-model-proposed-tool-sedimentation.md),
  [0034](docs/adr/0034-local-host-bridge.md) P2 host bridge (the 34th ADR; 0031 carries the P2
  update block).
- **Counts/version gated.** `just docs-check` (`scripts/check-docs.sh` + `check-doc-anchors.py`,
  never modify) checks relative links and heading anchors across README, AGENTS, docs and
  every component/release README (GitHub slug rules; missing targets and `#fragment`s),
  every `docs/*.md` linked from README, ADR `Status:`/`Date:`,
  README version vs `crates/host/Cargo.toml` + `kernel/src/protocol.mbt`, aggregate counts
  (`EXPECTED_CHECKS=1825`, `EXPECTED_MOON_TESTS=698`, no leftover `%%MOON_TESTS%%`) and
  "session record cannot be rewritten" wording. Do not sprinkle counts: the aggregate
  `just check` total is published only in README, `docs/verification.md` and `EXPECTED_CHECKS`;
  the MoonBit total in README and `EXPECTED_MOON_TESTS`; per-suite counts stay out of prose
  (suites print their own `ok` lines). Re-measure and bump README, `docs/verification.md` and
  both `EXPECTED_*` constants together when tests change. README's version must match the crate
  and component version lines. Current v0.20.0: **1825** shell checks (v0.19.3's 1441 + 382
  bridge-test + 2 deploy; deploy 122, tool-loop 289), **252** Rust tests, **698** MoonBit tests
  (wasm 116 / js **84** / native **498**; console **436** = src 89, server 67, core 67,
  launcher 132, session 41, db 40), **84** UI js tests, **1,297** wire assertions, **114** Node
  bridge/launcher tests, golden **43/43**, **34** ADRs; `build/ui/app.js` **1,423,796 B**;
  version **0.20.0** (P2 on v0.19.3; tags run only `release.yml`; all views on the Luna CSS
  Style API).
- **Update conventions.** When a change alters behaviour, a command, counts or layout, update
  the affected docs **in the same change**: current release notes (or a new
  `docs/releases/vX.Y.Z.md`), `docs/roadmap.md` when a phase ships, `docs/verification.md`,
  README, this map (and the WIT docs step); then run `just docs-check` and fix the docs, not
  the check. Claims must be measurable: benchmark numbers come from `bench/`, and what is
  unsolved is in [docs/limitations.md](docs/limitations.md), not implied to be fixed.
