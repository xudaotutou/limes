# Development

## Development loop

Keep the loop local and cheap; CI is a gate, not a build farm. The console is a MoonBit module
(`console/`) built on MoonBack 0.9.0 under `just`, so its inner loop is the MoonBit toolchain
(`just moon-check`, `moon test console/server`, `just console-check`, `just moon-console`), not
a Cargo LTO relink. The earlier Rust console served as the behaviour oracle during the port;
it has been removed and is no longer part of the tree or the build.

Every entry point here is a `just` recipe
([ADR 0022](adr/0022-moonbit-first-language-policy.md) §4): run `just <recipe>`, never
`sh path/to/script.sh`. The justfile owns the shell, the PATH and the quoting; `scripts/` and
`tests/` are what a recipe calls, and `just --list` is the surface. The one remaining
requirement is a POSIX `sh` on PATH while a recipe runs (Git Bash on Windows); a gate that runs
*inside* an image has no `just` and calls its script directly, which the doc for that gate says.

```bash
just check        # build the components + every offline check (no key, no network; several minutes)
just kernel       # MoonBit -> core wasm -> the harness components + the kernel fixture
just host         # limes for local work (glibc, fast iteration)
just host-musl    # the static musl binary that ships
just gateway      # host/test gateway: dynamic glibc (MoonBit native; needs gcc + ar)
just gateway-musl # Alpine-image gateway: dynamic musl (needs a musl C toolchain)
just gateway-tls-test  # offline HTTPS loopback smoke against the host gateway
just bindings     # regenerate kernel/gen* after editing the WIT

just moon-console          # build the MoonBit console: build/console/limes-console (native)
just moon-console-musl     # the same, static Linux via scripts/mooncc (what the image copies)
just moon-console-smoke    # loopback smoke: fail-closed, port 0, auth, static, body, SIGTERM
just moon-console-golden   # 43-case contract harness against golden transcripts
just console-image         # console image: static MoonBit console + build/ui + kubectl
just console               # aliases: console = moon-console, console-musl = moon-console-musl
just console-check         # type-check the console packages only
just console-test          # run the console packages' tests only
just console-dev           # debug console binary for running by hand
just ui           # build the browser UI into build/ui (MoonBit -> one ES module)
just ui-check     # type-check the UI without building it
just mcp          # limes-mcp: the client the model runs for external tools
just forge        # limes-forge (MoonBit): build a MoonBit .mbtx into a signed-off tool artifact
just forge-static # the static forge binary copied into limes:code-moonbit
just toolhost     # limes-toolhost (Rust): the digest-verifying tool runner
just toolhost-musl # static limes-toolhost for the code-moonbit and toolhost images
just audit        # limes-audit: verify, summarize, seal a chained ledger

just image        # Alpine image: limes + gateway + mcp + audit + harness components
just image-toolbox  # manual only: the shipped image + jj 0.48.0, no git (~63 MB; needs `image`)
just image-toolhost # limes-toolhost:dev: static toolhost + moonrun, no compiler, no key
just image-code-moonbit # limes:code-moonbit: the builder image (MoonBit + forge + toolhost)
just smoke-model  # one task against a real endpoint; skips unless LIMES_API_KEY is set
```

Each Rust crate also has its own test target — `just session-test`, `just mcp-test`,
`just audit-test` — and the suites that need a server start one on ports the operating system
picks (`tests/ports.sh`), so they can run in parallel with a build. The console's package
tests run in `just moon-test` (or `just console-test` for the console packages only); its
outer contract is the black-box harness in `console/tests/`, run in golden mode by
`just moon-console-golden` (`console/tests/run.sh --golden`). CI and release run the golden
harness and the loopback smoke (`just moon-console-smoke`) as separate gates; neither is
inside `just check`. `scripts/check-console-security.sh` is the console source gate in
`just check`, and `just console-image` builds the image from `build/console/limes-console`.

`just host-agent "..."` builds the host and runs one session against a real model; the
optional positional arguments after the task are the session id and the working directory:
`just host-agent "task" "session" "/path/to/workdir"`. `just run-hardened "..."` does the same
inside the two hardened containers.

Everything the justfile builds lands under `build/`: `build/components/` holds the harness
components (and the core wasm they are made from), `build/fixtures/` holds the pure kernel
component, `build/gateway/` holds both native gateway artifacts (host glibc and musl), `build/ui/` holds the console's
static UI bundle and `build/console/limes-console` is the MoonBit console binary. That is
separate from Cargo's root `target/` and from moon's `_build/`, which are toolchain output.

## Language policy

**MoonBit is the default for a new process, library, adapter or component.** Rust needs one of
the four exceptions in [ADR 0022](adr/0022-moonbit-first-language-policy.md) — the agent host
(wasmtime plus the OS layer), a deliberately independent second implementation
(`limes-audit`), an existing sandbox CLI (`limes-mcp`), or the digest-verifying tool runner
(`limes-toolhost`) — and the commit says which one. Existing Rust is not ported for its own
sake: a crate moves when it is being reworked for another reason.

The reason is the feedback loop and the disk, not a claim that Rust is slow in general. Measured
on one Linux AMD64 machine on 2026-12-18: a one-file `crates/host` change costs a **5m12s**
release relink (LTO over wasmtime) and the root `target/` stands at **11 GB**; a one-file
MoonBit change costs **2m41s** for the native console or **1m42s** for the seven kernel
components, and `_build/` stands at **816 MB**. Since `just check` needs `target/release/limes`
before any suite runs, the host relink is the common path. New work in MoonBit keeps that
number from growing; it does not shrink the host.

`just host` and the Rust test targets stay in the loop unchanged — the policy is about what a
new component is written in, not about removing the host.

## MoonBit modules and tests

The MoonBit side is six modules, each a `moon.mod` that picks its own backend with
`preferred_target`, so a per-module `moon` command takes no `--target` flag:

| module | `preferred_target` | what it is |
|---|---|---|
| `kernel/` | `wasm` | the kernel component |
| `gateway/` | `native` | the credential gateway, two dynamic artifacts (host glibc for tests, musl for the image; needs a C toolchain) |
| `ui/` | `js` | the browser bundle, one static ES module (needs node for its tests) |
| `console/` | `native` | the control plane on MoonBack 0.9.0: executable + `setup`/`start`/`serve`, HTTP adapter, config/token authentication, provider/MCP credential control plane, launcher, session reader |
| `edge/` | `native` | optional external-protocol adapter: OpenAI/Anthropic via `moonmuse`, ACP via `moonacp`, A2A via `moona2a`, Agent Skills via `moonskill`; not part of the gateway TCB |
| `forge/` | `native` | the tool artifact builder: `moon build` a `.mbtx`, digest it, write `tool.manifest.json`; in the `limes:code-moonbit` builder image, never in the runtime image, never holds a credential (ADR 0022 §3, ADR 0029) |

The root `moon.work` names all six, so one command from the repository root covers the
workspace: `moon check`, `moon build`, `moon test` each pick every module's own backend
(`moon test` prints one `Total tests` line per backend) and write to the single `_build/`.

The console module is one of the six members of the root `moon.work`; its packages are
`console/src`, `console/server`, `console/core`, `console/launcher`, `console/session` and
`console/db` (with `console/tests/` holding the Python black-box harness, not a MoonBit
package). `console/server` is the only package that imports MoonBack; `console/core`,
`console/launcher`, `console/session` and `console/db` are framework-free and testable
without a socket. `console/db` is the only package that calls SQLite: it uses
`moonbit-community/sqlite3@0.2.5` (Apache-2.0; SQLite 3.49.1; native+wasm; transitive
`moonbitlang/async`, declared 0.22.7 and resolved 0.22.11), schema v1/v2/v3/v4 and migrations
(P1a schema v2 adds `human_files` and `artifacts.from = 'declared'`; P1b schema v3 adds Git
source columns, `file_sessions.mode='repo'` and `projects`; tool sedimentation v4 adds `tools`,
`tool_builds`, `capability_grants` and append-only `control_events`), and the legacy importer. It has no C files or
hand-written SQLite bindings: `ffi.mbt` is a thin helper over `@sqlite3` with only two libc
`extern "C"` calls (`chmod` for the `0600` DB file, a no-op on Windows, and `rename` for
`.imported`); nested SQL uses `prepare_next`, nullable columns use `Value`, `changes()` uses
`SELECT changes()`, `Statement::finalize` errors are swallowed, and SQLite error text is
preserved. The P1a human-file and
declared-manifest helpers live in `console/launcher/human_files.mbt` and
`console/launcher/artifact_manifest.mbt`; P1b Git clone/push/token lives in
`console/launcher/git.mbt` and is a console control-plane dependency (the console image
carries `git`; the agent images do not).

```bash
just moon-check     # moon check --deny-warn across the workspace
just moon-test      # moon test across the workspace (wasm + native + js + native console/edge)
just edge-test      # optional edge protocol suite against a mock console
just provider-test  # console provider registry and keyless gateway lease
just moon-info      # pkg.generated.mbti for all six modules
just moon-info-check # fail if the tracked first-party interfaces drifted (runs in just check)
just moon-info-update # refresh the tracked interfaces after an intentional API change
just moon-fmt       # format first-party sources (including the console packages)
just moon-fmt-check # report formatting drift; runs in just check
just ui-check       # moon check ui (the UI module alone)
just gateway        # host/test gateway artifact (dynamic glibc); just gateway-musl for the Alpine one
just gateway-tls-test # the offline HTTPS smoke against the host gateway (also in just check)
just moon-console   # build/console/limes-console for local work
just edge           # build/edge/limes-edge (debug; optional)
```

MoonBit tests live next to the code in `*_test.mbt` (blackbox: the package's public API) and
`*_wbtest.mbt` (whitebox: its private members). The console's packages follow the same split:
`core` and `session` have blackbox tests; `launcher`, `server` and `src` have whitebox
tests; the code under test is compiled only for native. The gateway's tests live in
`gateway/src/*_wbtest.mbt` (config, auth/tags, route, ledger, MCP, provider lease), split out
of `main.mbt`.
`just check` runs `just moon-check` and `just moon-test` before the shell suites, so a
workspace or toolchain failure is the first thing the loop reports. The type check runs with
`--deny-warn` for all six modules. Two warning classes are silenced where they come from code
we do not own: `kernel/async-core` silences `deprecated` in its own `moon.pkg` (core 1.0
renamed `Set::add` -> `insert` and `@ref.new` -> `Ref(x)`; the aliases still compile, and
`kernel/async-core/README.md` says not to hand-edit the vendored sources), and the generated FFI packages silence
`unused_async` through `scripts/gen-abi-shim.sh`. No first-party package warns.

A fresh checkout needs network once for the registry dependencies: the UI's pre-1.0 mooncakes
packages, the console's `moonbitlang/moonback@0.9.0` + `moonbitlang/x@0.5.9`, and the optional
edge's `moonbitstack` protocol packages (`moonmuse`, `moonacp`, `moona2a`, `moonskill`,
`mooncat`). `moon test`
fetches them on first use, and CI warms the registry with `moon update` before
`just moon-test`. The kernel module has no third-party dependency and the gateway imports only
core, so those two stay offline. Building the Alpine image's gateway (`just gateway-musl`)
needs a musl C toolchain (for example `musl-tools` on Debian/Ubuntu); CI installs it. The
host gateway (`just gateway`) is dynamically linked against the host glibc, and its TLS
client dlopens `libssl.so.3`; [gateway/README.md](../gateway/README.md) explains the two
artifacts and why a static build broke.

Public interfaces are gated: the eighteen first-party `pkg.generated.mbti` files are tracked
(eight kernel packages, `gateway/src`, `ui/src`, and `console/src`, `console/server`,
`console/core`, `console/launcher`, `console/session`, `console/db`; the list is `INTERFACES`
in the justfile), `just moon-info-check` runs in `just check` after the tests, and a drift fails the
loop with the changed files; run `just moon-info-update` after an intentional API change and
commit the result. Formatting is gated: `just moon-fmt-check` runs in `just check` (and CI),
after the tests. The canonical form was applied in one migration commit (mostly `Int`/`UInt`
-> `Int32`/`UInt32` annotations, which are the same type by alias, and the redundant explicit
aliases in `moon.pkg` imports), so the check is whitespace-only from here on. Its scope is
first-party source only: generated `kernel/gen*`, vendored `kernel/async-core` and the
`kernel/interface` / `kernel/world` bindings are excluded.

`moon` writes build output to a `_build/` directory, so two runs on the same workspace in one
checkout can collide: pass `--target-dir <dir>` (e.g. `moon test --target-dir /tmp/limes-moon`)
to keep a scratch run out of it. Because the root `moon.work` names all six modules, every
artifact lands in the workspace `_build/` at the repository root, under the module's own
name: `_build/<target>/release/build/limes/{kernel,gateway,ui,console,edge}/...` — those are
the paths the `just kernel`, `just gateway`, `just ui`, `just moon-console` and `just edge`
recipes copy from.

## Console development

```bash
just moon-check                      # type-check the whole workspace, console included
moon test console/core               # one package's tests (also session, launcher, server, src)
just console-check                   # type-check the console packages only
just console-test                    # run the console packages' tests only
just moon-console                    # build/console/limes-console (alias: just console)
just moon-console-smoke              # real loopback smoke of that binary
just moon-console-golden             # contract harness against console/tests/golden/
just bridge-test                     # P2: built Linux bridge binary E2E with a scripted picker
```

- **The CLI contract is the help text.** `console/src/cli.mbt` defines the commands and flags
  (`serve`, `setup`, `start`, `down`, `bridge`, `version`, `help`); its `--help` output is what
  the deployment scripts and docs rely on. The operator guide is
  [docs/local-first.md](local-first.md).
- **One MoonBack contact point.** Only `console/server` imports
  `moonbitlang/moonback`; `console/src`, `core`, `launcher`, `session` and `db` stay
  framework-free. `scripts/check-console-security.sh` fails if MoonBack leaks out, if a
  module outside `launcher`/`src` names a provider key or spawns a process, or if a file write
  appears outside the allow-listed modules (`console/db` is allow-listed for the legacy
  `.imported` renames; with the community SQLite client there is no vendored `sqlite3.c` to
  exclude from the source scan).
- **Two session readers.** Rust `crates/session` serves the CLI and `limes watch`; MoonBit
  `console/session` serves the console. Keep their observable semantics in step: the shared
  parity corpus (`tests/fixtures/sessions/`) pins both readers to the same golden records in
  `just check`, and the golden black-box harness covers the console end to end
  ([ADR 0023](../docs/adr/0023-two-readers-one-contract.md)).
- **Tests and the harness.** Package tests live beside each console package and run under
  `just moon-test` (or `just console-test`). The outer contract is `console/tests/`: 43
  black-box cases over real loopback with fake runtimes and isolated homes, compared in
  golden mode with `console/tests/golden/` — 18 normalised transcripts captured from the Rust
  oracle before it was removed and 25 recorded from the candidate (the eight earlier candidate
  cases — `startup/startup_fail_closed` after the single-operator change, the three
  `local_create*` launcher cases after the local-audit/Kiri `--user` change, the two `tools_*`
  cases for `GET /api/tools`, `launcher/local_create_idempotent` for the control-plane
  `request_id`, and `write/messages_idempotent` for the human-channel `request_id` — plus the
  17 re-recorded on 2026-12-21 for the DB-backed store and `console.db` error text); the
  manifest records each case's `recordedFrom` provenance. `just moon-console-golden` wraps
  that run; `run.sh` defaults to golden mode when no oracle binary is present. CI and release
  run it and `just moon-console-smoke`; neither is part of `just check`. Runtime-protocol
  differences are advisory unless `--strict-runtime-protocol` is given. New or intentionally
  changed cases are recorded from the candidate with `run.sh --record-golden --case/--group`
  ([ADR 0024](../docs/adr/0024-candidate-recorded-goldens.md)); the oracle modes
  (`--oracle-bin`, `--oracle-only`, `--write-golden`) remain for an externally supplied Rust
  console binary.
  [console/tests/README.md](../console/tests/README.md) has the options.
- **The goldens are regenerated only deliberately.** `console/tests/run.sh --write-golden`
  needs an externally supplied Rust oracle binary (`--oracle-bin`) and rewrites
  `console/tests/golden/`; review the diff like a contract change.

### Local host bridge development (P2)

The P2 host bridge ([ADR 0034](../docs/adr/0034-local-host-bridge.md)) is a loopback HTTP
service the **browser** calls directly; the console server never calls it and stays
read-only/no-spawn. Its Linux implementation lives in `console/src/bridge.mbt` (protocol,
walker/hash, grants, picker, `bridge` CLI) and is started/stopped by the `start`/`down`
bootstrap in `console/src/start.mbt`/`bootstrap.mbt`; the Node counterpart is
`tools/limes-launcher/lib/bridge.mjs` (protocol/walker/picker) plus
`lib/bridge-main.mjs` (`bridge` child, token env, state file, detached spawn, health probe,
`up`/`down` start/stop) wired through `lib/entry.mjs`/`lib/cli.mjs`/`lib/args.mjs` (state file
`<state-dir>/host-bridge.json`, `0600`, `{pid,url,origins,started_at}`, no token). The UI's
bridge client and Open a folder / Save to folder views live in `ui/src/` (host capabilities
from `GET /api/host`, bridge fetch with the bridge token, summary/skipped/confirm,
candidates/plan/warning); the token never goes to the console and the console token never
goes to the bridge.

How to run the bridge tests and picker without a desktop:

```bash
just bridge-test                 # built Linux bridge binary + scripted LIMES_HOST_BRIDGE_PICKER
moon test console/src            # bridge protocol/lifecycle/picker/CLI unit + loopback tests
node --test tools/limes-launcher/test/*.test.mjs   # Node bridge + launcher lifecycle tests
just ui-test                     # jsdom wire test with a fake bridge server
```

- **Headless picker.** Set `LIMES_HOST_BRIDGE_PICKER` (or `--picker CMD`) to a host-owned
  command whose stdout's first line is the chosen directory; the bridge passes
  `LIMES_HOST_BRIDGE_PURPOSE` (`snapshot`/`save`). The test suites use a scripted picker so no
  GUI or `zenity`/`kdialog` is needed. On a real Linux desktop, install `zenity` or `kdialog`
  (auto-detected) or set the override; Windows uses PowerShell `FolderBrowserDialog` (injectable
  in tests, not exercised on a Windows runner).
- **Where the rules live.** Skip/secret lists, limit defaults (`LIMES_HOST_BRIDGE_MAX_FILES`
  200, `LIMES_HOST_BRIDGE_MAX_BYTES` 128 MiB, `LIMES_HOST_BRIDGE_MAX_FILE_BYTES` 32 MiB),
  changed-since-snapshot and the path/symlink checks are specified in
  [ADR 0034 §2](../docs/adr/0034-local-host-bridge.md#2-browser--bridge-protocol-v1) and
  tested at four layers: `console/src` package + loopback tests, Node `bridge.test.mjs`, the
  built-binary `tests/host_bridge_tests.sh` (in `just check`), and the UI js/wire tests. The
  container smoke (`tests/console_container_tests.sh`) adds `host_bridge` lifecycle checks;
  it is Docker/CI-only (not in `just check`; CI `packaging` + release `publish`). Keep the
  Linux and Node walker/protocol rules in step — they are two
  implementations of one protocol.
- **No DB/audit work.** The bridge holds no DB and no console audit rows; Open a folder reuses
  the existing upload/create path (`attach` audit on create) and Save to folder reuses the
  existing artifact download (`artifact_download`). Do not add a table, migration or audit
  action for P2; grants are in memory and no folder path is persisted.
- **Console env.** `LIMES_HOST_BRIDGE_URL`/`LIMES_HOST_BRIDGE_TOKEN` are validated in
  `console/core/config.mbt` (both or neither, loopback URL, 64-hex token, redacted Debug);
  `GET /api/host` reports `host_bridge` only there. `start`/`up` forward them only when the
  bridge is healthy; a bridge failure warns and continues (`host_bridge: null`).

## Tool-loop development

The Wasm tools closed loop (`limes-forge` → `limes-toolhost` → console registry/DB → gateway →
`limes-mcp`) has its own recipes and suites; the operator guide is
[mcp.md](mcp.md#the-tool-loop-closed) and [local-first](local-first.md#tools-wasm-tool-artifacts),
and the decisions are [ADR 0029](../docs/adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)
and [ADR 0033](../docs/adr/0033-model-proposed-tool-sedimentation.md). Phase 1 adds the
model-proposed path: `limes_control`/`tool.propose` on `POST /mcp` → validation against
`schemas/tool-manifest.v1.json` + digest/size caps (`console/launcher/tools.mbt`) → candidate
artifact under `<home>/tools/candidates/` → `console.db` schema v4 (`tools`/`tool_builds`/
`capability_grants`/append-only `control_events`) → active materialization under
`<home>/tools/active/<name>/` → operator-preprovisioned `limes-toolhost serve --tools-dir`
serving `/mcp/<name>`; grants/rejections/revocations go through the console's **Proposals**
view (`ui/src/proposals.mbt`, wired in `ui/src/main.mbt`; its styles are in `ui/src/styles.mbt`
with the other views' Luna CSS Style API modules — the page shell is only the base/token
layer) or `/api/tool-proposals`, and
the console merges operator-registry + active DB tools +
`limes_control` into per-session
catalogs (`<home>/mcp/catalogs/<session>.json`). The toolhost has no DB, compiler or key.
The manual `serve <manifest...>` + `register` path remains for external/manual artifacts.

```bash
just forge           # build/forge/limes-forge (native, for local work)
just forge-static    # build/forge/limes-forge-static: static, what limes:code-moonbit copies
just toolhost        # build/toolhost/limes-toolhost (Rust release)
just toolhost-musl   # build/toolhost/limes-toolhost-musl: static, what the images copy
just image-toolhost  # limes-toolhost:dev: static toolhost + moonrun, no compiler, no key
just image-code-moonbit # limes:code-moonbit: the builder image (MoonBit + forge + toolhost)
just tool-test       # builder -> manifest -> digest -> toolhost -> MCP (artifact suite)
just tool-loop-test  # end-to-end: manual build -> register -> serve -> hot add -> call, plus
                     # model-proposed auto/pending -> grant/reject/revoke -> call -> session/shared/no-URL
```

- **The control MCP and operator API** live in `console/server` (`/mcp`, `/api/tool-proposals`,
  consumed by the UI's Proposals view and wire-test fakes,
  the effective-control refresh and catalog writes) with rules in `console/core`/`console/db`;
  `console/launcher/tools.mbt` owns validation and the host-owned `<home>/tools/` candidate/active
  store. The gateway's only new piece is `session_header`: it adds `x-limes-session-id` from its
  own session config when the console's `limes_control` lease says true, never for external
  servers. The toolhost's directory mode is `crates/toolhost` (`serve --tools-dir`; tests in
  `crates/toolhost/tests/serve_dir.rs`).
- **`limes-toolhost register`** (`crates/toolhost/src/register.rs`) is the manual operator
  helper: manifest → registry `servers` entry + `sessions` allowlist, verifying the manifest and
  entry digest, idempotent and atomic; `--print` previews the server entry. Its unit tests run
  with `cargo test -p limes-toolhost`; the shared contract tests run in `just tool-test`. The
  console remains the registry's validator and catalog generator (reserved names
  `limes_control`/`limes_tool_*` are rejected there).
- **The builder image is `limes:code-moonbit`.** `just image-code-moonbit` depends on
  `forge-static` and `toolhost-musl` and copies both binaries; there is no separate builder
  image. The `forge` grant (`LIMES_ALLOW_FORGE`) is enforced best-effort for direct
  `limes-forge` commands in `crates/host/src/agent_host.rs`; the image is the real gate.
- **The toolhost service image is `limes-toolhost:dev`** (`Containerfile.toolhost`): static
  toolhost + `moonrun`, no compiler, no key. Its network rule — loopback for a host process,
  `0.0.0.0` inside a private Compose/session network reachable only from the gateway — is in
  [deploying](deploy.md#tools-and-the-toolhost-image). For Phase 1 it is pre-provisioned once
  with `--tools-dir`; see `deploy/toolhost-k8s.example.yaml` and
  [k8s/README.md](../k8s/README.md#tool-sedimentation-phase-1-adr-0033).
- **The registry hot-reloads** in `console/server`: an MCP-touching request notices a changed
  `LIMES_MCP_CONFIG_FILE`, re-validates and replaces the operator state, then layers active DB
  tools and `limes_control` on top and rewrites the global and per-session catalogs; a bad edit
  (including a reserved name) keeps the last good state. Tool grants/revokes rewrite the
  catalogs and the `--tools-dir` toolhost rescans on the next request. No polling thread.
- **Env for the tool plane:** `LIMES_TOOLHOST_URL` (base URL for active DB tools; empty =
  `served:false`), `LIMES_TOOL_AUTO_GLOBAL` (empty-permission auto scope shared instead of
  session), `LIMES_TOOL_PROPOSALS` (default on; off disables `/mcp` proposals/`limes_control`),
  `LIMES_LAUNCHER_MCP_INTERNAL_URL` (console self URL for `limes_control`) and
  `LIMES_MCP_INTERNAL_TOKEN`; `limes-console start` forwards the three `LIMES_TOOL_*` names.
  The operator registry is optional for DB tools/control; with no registry, no toolhost URL
  and no control URL, MCP stays disabled and no catalogs are written.
- **No typed `tools` import.** The five-import contract is final; the constrained `limes-mcp`
  bridge is the call path ([ADR 0029](../docs/adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)).
- **The E2E suite is `tests/tool_loop_tests.sh`** (wired into `just check`): the manual path
  (build/test, register/serve, tool-first call, forge refusal, hot-add, ledger line) plus the
  model-proposed path (pure-compute auto → catalog/call, pending → grant → call,
  reject/revoke, session versus shared, no-toolhost-URL fact). It is offline (scripted model,
  loopback services) like the other shell suites.
- **CI packaging job.** `.github/workflows/ci.yml`'s `packaging` job builds both dev images
  and smokes them: `limes-toolhost:dev` runs a fixture through `run`, and `limes:code-moonbit`
  runs `limes-forge build` + `limes-forge test` inside the image. The dev container has no
  container runtime, so the images themselves are validated in CI. These dev-only images are
  not built by `release.yml`; a tag relies on main CI at the same commit for them (see
  [CI and release workflows](#ci-and-release-workflows)).

## UI and CSS development

The browser UI is the `ui/` MoonBit module (`preferred_target = "js"`), compiled with luna to
one ES module plus the static page shell (`ui/site/index.html`). `ui/src/main.mbt` owns the app
state and view wiring, `ui/src/proposals.mbt` is the operator **Proposals** view and
`ui/src/files.mbt` the file/Projects views; P2 adds the **Open a folder…** (New session) and
**Save to folder…** (Files view) panels: `ui/src/bridge.mbt` holds the bridge client (host
capability from `GET /api/host`, bearer bridge fetch, summaries/candidates/plan/warnings) and
the panels, wired in `main.mbt`/`files.mbt`; its styles are the Luna CSS Style API module
`ui/src/bridge_styles.mbt` (included in `luna_styles()`/`luna_css()`), so `ui/site/index.html`
stays the base/token layer only. The other CSS modules are `ui/src/styles.mbt` (shared +
Proposals + sheet), `ui/src/shell_styles.mbt` and `ui/src/files_styles.mbt`. js helpers are
whitebox-tested in `ui/src/bridge_wbtest.mbt`, and the wire coverage is in
`ui/test/wire.test.mjs` (a fake bridge HTTP server; no-bridge shows the fact instead of the
controls). `just ui` builds `build/ui/app.js` and copies `ui/site/index.html` to
`build/ui/index.html`; `just ui-check` type-checks the module and `just ui-test` runs the
jsdom wire test (`node ui/test/wire.test.mjs`) after the build.

**CSS architecture (v0.19.3).** Every view is on the **Luna CSS Style API** (completing the
v0.19.2 Proposals pilot). `ui/site/index.html` is a **1,831 B** base/token layer only: `:root`
design tokens + `color-scheme`, the element reset (`*`, `html`/`body`, form controls, `ul`),
`#app` viewport height and generic `:focus-visible`/`::selection` — 11 selectors / 39
declarations, no view selector, `@media` or keyframe. The views' **249 top-level immutable
`@css.Style` values** and **226 class helpers** (v0.19.3: 225 / 199; P2 adds 24 / 27 in
`bridge_styles.mbt`) live in `styles.mbt` (911 lines: shared
primitives, Proposals, `luna_styles()`/`luna_css()`/`install_luna_styles()`),
`shell_styles.mbt` (1,354 lines: page layout, auth, sidebar/New, detail, timeline,
failure/subtasks, composer/say, Tools), `files_styles.mbt` (1,389 lines: attachments,
Files, human files, git, Projects/project form) and — since v0.20.0 — `bridge_styles.mbt`
(447 lines; the P2 **Open a folder…** summary and **Save to folder…** panels, 24 styles /
27 class helpers, included in `bridge_styles()`/`luna_styles()` so the base-only `index.html`
is byte-identical to v0.19.3's). Helpers keep the existing marker classes
first and append generated atomic classes; state/attribute variants use `.when`; hover,
focus-visible, disabled, placeholder and media queries stay in the Style API; descendant and
compound rules become per-element atoms. `luna_css()` resolves
`@css.stylesheet(luna_styles())` over all styles and `install_luna_styles()` injects
`<style id="luna-css">` once before first render, after the base block. There is no legacy
registry, `with_vars`, inline style, `files_css()` or `files-styles` runtime injection.
`ui/src/moon.pkg` imports `mizchi/luna/x/css`; the pinned `mizchi/luna@0.26.2` supports the
typed Style API while the linked upstream CSS page documents the older string API.
**Mapping:** 271 unique old declarations / 252 old rule blocks → 239 in the generated sheet
+ 39 in the base layer (7 overlap, 0 unaccounted); 245 old selectors mapped (v0.19.3). At
v0.19.3 the generated `#luna-css` was **8,219 B** (276 atomic selector rules; 19 media
blocks: 11 at 900px, 8 at 520px); v0.20.0 adds the P2 panel rules in `bridge_styles.mbt` and
measures **8,625 B** (+406 B), **290 atomic selector rules** (+14, counting `._hash` incl.
`:hover`/`:focus-visible`/`:disabled` and media atoms; 258 plain base `{` rules) and **22
media blocks** (+3: P2 520px action-fill flex, save-panel-actions width+margin, save-actions
width). The P2 DOM keeps its marker classes (`.snapshot-panel`, `.save-folder-panel`,
`.save-candidate`, ...; `#open-folder` = `attach-button open-folder`, `#files-save-folder` =
`cancel files-save-folder`) and the helpers append atoms exactly like the other views.
**Tests:** `styles_wbtest.mbt` covers the sheet/declarations/markers+atoms/variants;
`styles_migration_wbtest.mbt` (still 6 tests, extended in place) asserts the full
old-declaration manifest, helper→atom wiring for shared/shell/Files/Proposals and the P2
`bridge_styles.mbt` helpers (P2 declarations added to the migrated manifest, P2 marker
selectors in the atomic-only negative list, 28 P2 helper cases, P2 state/media atoms, P2
helpers in the purity list), state variants and purity;
`bridge_wbtest.mbt` (+11 tests) covers the P2 helpers; `ui/test/wire.test.mjs` (**1,297**
assertions) asserts the base layer, wired atoms per view (including the P2 panels), the
fake-bridge flows and one unchanged `#luna-css`; totals are **84** js tests / **1,297** wire
assertions (v0.19.3: 73 / 1,131). See
[ui/README.md](../ui/README.md#css-architecture-v0193) for the architecture and migration
guidance. **Bundle tradeoff:** `build/ui/app.js` is 1,423,796 B at v0.20.0 (+175,059 B over
v0.19.3's 1,248,737 B; v0.19.3 was +138,762 B over v0.19.2 and +257,304 B over v0.19.1)
while `index.html` stays the 1,831 B base layer. The optional
static-compile/minify/Playwright follow-ups and the measurements are in the
[v0.19.3](releases/v0.19.3.md#tradeoffs-and-measurements) and
[v0.20.0](releases/v0.20.0.md#verification) release notes.

## CI and release workflows

**Tags run only `release.yml`.** `ci.yml` triggers on `main` pushes, pull requests and manual
dispatches; `release.yml` triggers on `main`, `v*` tags and dispatch (with a `push` input,
default true). Nothing publishes until release `verify`, `artifacts` and `integration` have
all passed.

**CI jobs (parallel).**

| job | what it runs |
|---|---|
| `test` | build (`just kernel && just host && just gateway && just gateway-musl`), `just bindings`, `just moon-check`, `just moon-test`, console smoke + golden, full `just check`, optional edge suite, Node launcher suite, `just check-imports` |
| `ui` | `just ui-check`, `just ui`, jsdom setup and `just ui-test` (the bundle + wire test) |
| `integration` | `just kernel`, `cargo test --release -p limes --test concurrency`, `--test provider_conformance` (shares the `test` rust-cache via `shared-key: test`) |
| `packaging` | dev images (`limes-toolhost:dev`, `limes:code-moonbit`) + smokes; `limes:dev` and both console variants once (`just console-images`); Kiri-slim/full assertions; `just console-container-test` with `REQUIRE=1` |

**Release jobs.**

| job | what it runs |
|---|---|
| `verify` | full offline suite (`just check`, with bubblewrap installed so the local-sandbox checks run), console smoke + golden |
| `artifacts` | Rust musl binaries in parallel with the MoonBit chain (`kernel`, `gateway-musl`, `ui`, `console-musl`), artifact checks, `just ui-test`; uploads `image-artifacts` (~35 MB) |
| `integration` | Rust `concurrency` + `provider_conformance`, `just edge-test`, Node launcher suite |
| `publish` | `needs: [artifacts, verify, integration]`; installs `just`, downloads artifacts and restores exec bits, rebuilds both `:release` images from the GHA cache, runs the baseline image smokes plus `just console-container-test` against `:release`, then logs in, pushes, attests and writes the summary |

**Coverage map.** Full offline suite/MoonBit/shell/bwrap/security/docs/tool-loop: CI `test` +
release `verify`. Console smoke/golden: `test` + `verify`. UI bundle + jsdom wire test: CI
`ui` + release `artifacts` (the UI js package tests run in `just moon-test` inside `test` /
`verify`). Rust integration/edge/launcher: CI `integration`/`test` + release `integration`.
Images + container smoke: CI `packaging` (dev images) + release `publish` (`:release`
images). **P2 additions:** `bridge-test` is part of `just check`, so it runs in CI `test` +
release `verify`; the Node bridge/launcher suite runs in CI `test` + release `integration`;
the container smoke's `host_bridge` lifecycle assertions run in CI `packaging` + release
`publish`. **Main/PR CI only:** the dev-only images (`limes-toolhost:dev`, `limes:code-moonbit`
builder), the Kiri-slim console variant and `just bindings`. A tag relies on main CI at the
same commit for those; release does not build or publish the builder/toolhost images.
`just console-container-test` honours `CONSOLE_BIN`, `CONSOLE_IMAGE` and `SESSION_IMAGE`
overrides (defaults unchanged); release points it at `:release`.

**Local dispatch guidance.** Before a tag, use branch dispatches: `gh workflow run ci.yml
--ref <branch>` and `gh workflow run release.yml --ref <branch> -f push=false` (build/test
only; `push=false` does not publish). `gh run list`/`gh run watch` follow them. The release
`publish` job only runs after the other three; `push` defaults to true on a dispatch and is
ignored by `verify`/`artifacts`/`integration`. Timings measured on the final v0.19.3 branch
dispatch and release runs (CI 50988068014 / release 50988072082; full table in
[verification](verification.md)): CI `test` **~10m54** (654 s; was 19m07) on the branch and
14m10 on the slower main runner, `ui` ~1m53, `integration` ~3m24, `packaging` ~7m17 (was
428 s); release `verify` ~9m32 (572 s), `artifacts` ~5m27 (327 s), `integration` ~3m53
(233 s), `publish` 62 s without a push and ~1m47 on a tag (was part of the 1088 s single
job); release wall ~10m34–10m58 (was 18m08). P2 adds `bridge-test` and the Node bridge tests;
expect a little more. The final main/tag run gates a release; dispatch numbers are
measurements, not a claimed tag result.

**Branch/tag protection.** Required-check contexts change: `ci` no longer runs on tags, and
the release job names are now `verify`, `artifacts`, `integration`, `publish` (CI: `test`,
`ui`, `integration`, `packaging`). Update branch/tag protection or ruleset required checks
before tagging.

**Validation findings (v0.19.3).** (1) The new `publish` job lacked `just` (only it runs
`just console-container-test`); commit `38ef57e` adds the install step. (2) The Rust
`two_sessions_overlap_instead_of_queueing` test flaked once on a loaded runner at 3.26 s
against its old 2.6 s ceiling while the sessions did overlap; commit `1dffbb3` uses 2.5 s
commands and a 4.5 s ceiling (queued >5 s, overlapping ~3.1–3.3 s locally; property
unchanged). See [verification](verification.md) for what each job covers and the
[v0.19.3 release notes](releases/v0.19.3.md) for the full tables and validation notes.

## Layout

```
kernel/wit-agent/world.wit        the agent contract (imports + run/prompt/version)
kernel/wit/world.wit              the pure kernel contract, for the test fixture
kernel/loop/loop.mbt              the agent loop, in the guest (async), parameterised by a Profile;
                                  reads the `execute-stream` chunks and drops early on a pattern
kernel/agent/agent.mbt             the `minimal` harness: an entry package over the loop
kernel/harnesses/plan/plan.mbt     the `plan` harness: the same loop, a different policy
kernel/src/protocol.mbt           typed action compilation and validation (exec stop_on/hang_s/stream)
kernel/src/prompt.mbt             everything the model sees, ~450 words
kernel/gen-agent/, kernel/gen-agent-plan/, kernel/gen/
                                  wit-bindgen output (committed; just bindings re-applies)
crates/host/src/main.rs            the CLI entry point
crates/host/src/cli.rs             run / sessions / show / watch (timeline + live command tail)
                                   / say / stop / ship / adopt / doctor
crates/host/src/agent_host.rs      the imports: process, batch, stop-on/hang, streaming, live
                                   command log, disk, HTTP, meter
crates/host/src/tasks.rs           background tasks and sub-agents, one driver thread per tree
crates/host/src/llm.rs             provider shapes, retries, error codes, context discovery
crates/host/src/exec_log.rs        the chained record of every command the host started
crates/host/src/budget.rs          one spend ceiling for a whole session tree
crates/host/src/reaper.rs          subreaper: adopt, sweep and reap what a command left behind
crates/host/src/workspace.rs       the disposable workspace: copy in, diff out
crates/host/src/kernel_host.rs     drives the kernel test fixture
crates/host/src/sessions.rs        session layout, meta.json, the per-session flock
crates/host/tests/concurrency.rs   regression: sessions overlap, one owner per session
crates/session/                    the Rust session reader (CLI + limes watch)
console/src/                       executable + Linux host setup/start/down bootstrap + serve (CLI: cli.mbt);
                                   P2 local host bridge (`bridge.mbt`: loopback protocol, walker/hash,
                                   picker, grants, `bridge` command) and bridge start/down lifecycle
console/server/                    the only MoonBack importer: routes, middleware, static, bodies,
                                   session-file handlers (`files.mbt`: upload streaming, workspace,
                                   sources, diff, artifacts, P1a `/human-files`, `/api/host`; reads
                                   from launcher/db), P1b `/api/projects`, `/export/patch`, `/push`,
                                   the model-facing `/mcp` control endpoint and `/api/tool-proposals`
                                   (Phase 1 tool sedimentation; control/operator writes through
                                   `console/db`/`console/launcher/tools`)
console/core/                      config (incl. tool env), ids, token authentication, console audit
                                   (via `console/db`), quota, retention, MCP registry + effective
                                   control/catalog helpers (registry + DB active tools +
                                   `limes_control`, per-session catalogs) and LLM provider
                                   registry/lease
console/launcher/                  socket launcher (Engine API; Kiri/Docker/Podman profiles, soft stop),
                                   legacy host-CLI profiles, K8s Pods, launch records (via `console/db`),
                                   probes; session file store (`files.mbt`: uploads, sources, workspace,
                                   snapshot blobs, artifacts, `FileLimits`), P1a human files
                                   (`human_files.mbt`), the declared-manifest reader
                                   (`artifact_manifest.mbt`: `outputs/artifacts.json`), P1b Git
                                   clone/push/token/project materialization (`git.mbt`), and the
                                   Phase 1 tool artifact store (`tools.mbt`: validation,
                                   candidates, active materialization)
console/db/                        sixth console package: SQLite through
                                   `moonbit-community/sqlite3@0.2.5` (SQLite 3.49.1, native+wasm;
                                   transitive `moonbitlang/async`, declared 0.22.7 and resolved
                                   0.22.11), schema v1/v2/v3/v4 + migrations, legacy importer,
                                   launches/audit/file-facts/human_files/projects/Git-source APIs and
                                   the tool/build/grant/control-event APIs (`tools.mbt`), plus the
                                   thin `ffi.mbt` helper (libc `chmod`/`rename` externs only; no C
                                   files or hand-written SQLite bindings); only package that calls
                                   SQLite; statically linked; ADR 0032/ADR 0033
console/session/                   MoonBit session reader for the console
console/tests/                     black-box contract harness, fake runtimes, golden store (P1a
                                   human files/declared manifest, P1b Git/Projects/push/patch and
                                   P2 host bridge are covered by package/UI/smoke tests, not the
                                   43 golden cases)
tools/limes-launcher/              Windows/Kiri host entry (Node, standard library only): `up`/`down`/
                                   `status`, `bridge` child (`lib/bridge.mjs`), detached bridge
                                   lifecycle/state file, PowerShell `FolderBrowserDialog` picker
                                   (injectable/override), `test/*.test.mjs`
edge/                              optional MoonBit ASGI edge: OpenAI/Anthropic, ACP, A2A, skills
ui/                                 the browser UI: MoonBit + luna, one static ES module; the
                                    operator Proposals view is `ui/src/proposals.mbt` (helpers in
                                    `proposals_wbtest.mbt`; wire coverage in `ui/test/wire.test.mjs`);
                                    P2 Open a folder / Save to folder views + bridge client in
                                    `ui/src/bridge.mbt` (helpers in `bridge_wbtest.mbt`; fake-bridge
                                    wire coverage); CSS: base/token layer only in
                                    `ui/site/index.html` (1,831 B) plus every view on the Luna CSS
                                    Style API in `ui/src/styles.mbt` (shared + Proposals),
                                    `shell_styles.mbt`, `files_styles.mbt` and
                                    `bridge_styles.mbt` (`styles_wbtest.mbt`,
                                    `styles_migration_wbtest.mbt`), with
                                    `mizchi/luna/x/css` imported in `ui/src/moon.pkg`
crates/mcp/                         limes-mcp: JSON-RPC through the gateway, no credential here
crates/audit/                       limes-audit: verify, summarize, export, seal a chained file
crates/tool-contract/               tool manifest/digest/policy contract + shared validators
crates/toolhost/                    limes-toolhost: serve (manifest mode or --tools-dir directory
                                    mode, per-tool /mcp/<name>, hot reload)/run/register a verified
                                    tool artifact (no DB, compiler or credential; shells out to
                                    moonrun)
forge/                              limes-forge (MoonBit): build/test/inspect a tool artifact
gateway/moon.mod                  the gateway module (`preferred_target = "native"`)
gateway/src/main.mbt              the credential gateway (MoonBit native): forwards model
                                  calls, injects a console lease or legacy key
gateway/README.md                 the two gateway artifacts, TLS/dlopen constraints, HTTPS smoke
gateway/tests/tls_smoke.sh        offline HTTPS loopback smoke (`just gateway-tls-test`, just check)
build/components/                 the harness components (and their core wasm)
build/fixtures/                   the kernel component, built but never shipped
build/gateway/                    both gateway artifacts: host glibc (`just gateway`) and musl
                                  (`just gateway-musl`)
build/console/                    the MoonBit console binary (`just moon-console`)
build/edge/                       the optional edge binary (`just edge`)
build/ui/                         the console's static UI bundle (`just ui`)
build/forge/                      limes-forge (`just forge`, `just forge-static`)
build/toolhost/                   limes-toolhost (`just toolhost`, `just toolhost-musl`)
tests/                            offline checks + mock OpenAI endpoint and mock provider;
                                  `tool_artifact_tests.sh` and `tool_loop_tests.sh` cover the
                                  tool plane (the latter runs in `just check`); P2
                                  `host_bridge_tests.sh` (`just bridge-test`, in `just check`)
                                  drives the built Linux bridge binary with a scripted picker
deploy/                           Compose, Kubernetes, the console, and the ephemeral override
deploy/container/Containerfile    Alpine + static limes + dynamic-musl gateway + libssl3 +
                                  mcp + audit + components
deploy/container/Containerfile.console
                                  runtime image: static MoonBit console + build/ui + kubectl
deploy/container/Containerfile.console-image
                                  builds the static MoonBit console in a builder stage
deploy/container/Containerfile.code-moonbit
                                  builder image: Debian bookworm + MoonBit + limes-forge +
                                  limes-toolhost; copies the host glibc gateway artifact
deploy/container/Containerfile.toolhost
                                  toolhost service image: static limes-toolhost + moonrun,
                                  no compiler, no key, user 1000:1000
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
