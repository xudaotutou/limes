# MoonBit ecosystem survey

**Status: survey snapshot, 2026-12-19. Not a benchmark and not a migration plan.** It answers one
question — which of the components in this repository have a MoonBit open-source replacement
worth taking — and records the evidence so the next person does not repeat the search. No
candidate was integrated, sized or security-reviewed here; versions, download counts and
capabilities are the registry's and the projects' own claims.

Sources: the mooncakes.io registry (`/api/v0/modules`, `/api/v0/search`, `/api/v0/modules/<name>`)
and the projects' GitHub repositories, read on 2026-12-19.

## The ecosystem in numbers

mooncakes.io reports **4,577 modules / 41,348 packages / 77.5M lines / 14.6M downloads**. Most
modules are Apache-2.0 (3,360) or MIT (1,044), which matches this repository's licence. The
publishing organisations that matter here are `mizchi` (223 modules), `moonbit-community` (185),
`moonbitstack` (157), `bobzhang` (153), `tonyfettes` (120), `moonrockz` (112) and the first-party
`moonbitlang` (53). There are real HTTP/TLS stacks, MCP SDKs, JSON Schema validators, crypto,
archives, diff, CLI builders, a PTY and process layer, and two independent WebAssembly runtimes.

What Limes already takes from the ecosystem (direct dependencies):

| module | package |
|---|---|
| `ui/` | `mizchi/luna`, `mizchi/js*` |
| `edge/` | `moonbitstack/moonmuse`, `moonacp`, `moona2a`, `moonskill`, `mooncat`, `moonasgi`, `moonfetch` |
| `console/` | `moonbitlang/moonback`, `moonbitlang/x` |
| `gateway/` | `yzyqwd/moonleak` (the redaction engine) |
| `forge/` | `moonbitlang/x` |
| `kernel/` | none (core only; `async-core` is vendored) |

## Component by component

Verdicts: **take** = a real candidate exists and the swap is small; **if touched / decision** =
feasible, but the trade-off needs an ADR-level call; **do not** = the current choice is a
deliberate boundary, not a gap.

| component | today | MoonBit candidate(s) | verdict |
|---|---|---|---|
| `crates/host` (wasmtime 51 + OS layer) | Rust, 18k lines | `mizchi/wasmtime` (Wasmtime C API bindings, v0.1.7, 159 dl), `Milky2018/wasmoon` (full runtime, 34★, active) | **do not** — see below; `wasmoon` is the one to watch |
| `crates/audit` | Rust, 2.6k lines | `moonbitstack/mooncrypt`, `cc06b/mooncry`, `moonbitlang/x/crypto` | **do not** — ADR 0022 exception (b): a second implementation in another language is the feature |
| `crates/session` | Rust reader + MoonBit twin | — | **do not** — ADR 0023: two display readers, one shared corpus + golden gate |
| `crates/mcp` (sandbox MCP client, 1.2k lines) | Rust, static, `ureq` + `serde_json` | stdlib `moonbitlang/core/async/http`, `moonbitstack/moonfetch` (6.6k dl), `gaato/mttp` (1.8k dl); CLI `mizchi/admiral` (18.6k dl) / `Yoorkin/ArgParser` (108k dl) | **if touched** — a generic HTTP client, not an MCP SDK (see below); ADR 0022 exception (c) |
| `crates/toolhost` + `crates/tool-contract` (840 lines) | Rust verifier/runner | `colmugx/mcp` (14.2k dl, server+client, stdio/HTTP, ~2 deps), `moonbitstack/moonmcp` (1.9k dl, 18 deps), `moonbitstack/moonschema` / `colmugx/json-schema`, `proton_process` / stdlib async process | **if touched / decision** — feasible; ADR 0022 exception (d) keeps the Rust verifier independent |
| `crates/gateway` | MoonBit, raw HTTP proxy, OpenSSL via `dlopen` | `moonbitstack/moontls` (pure-MoonBit TLS 1.2/1.3, 14.1k dl), `moonnet`, `moonfetch`, `mooncrypt` | **decision** — would remove `libssl3`/libc coupling but expands the gateway TCB; ADR 0015 says no |
| `console/` | MoonBit, MoonBack | `moonschema` / `colmugx/json-schema` (schema validation); `mooncli` / `admiral` (CLI); `xlog` / `moonlog` (logging); `moonseed` (random) | **take** for schema validation if the manifest schema grows; the rest is optional and golden-pinned |
| `forge/` | MoonBit | `proton_process`, `mooncrypt` | nothing urgent |
| `tools/limes-launcher` | Node, ~1.6k lines, stdlib only | `mizchi/admiral` or `mooncli` + `proton_process`/`proton_shell` (Windows/Linux/macOS) | **if touched** — the blocker is Windows build/distribution, not capability |
| `ui/`, `edge/` | MoonBit + community | — | already riding the ecosystem |
| `crates/host` deps (`similar`, `tar`, `flate2`, `sha2`, `ureq`) | Rust | `piediff`/`moondiff`, `bobzhang/tar`, `moonbit-community/flate`/`moonzip`, `mooncrypt`, `moonfetch` | **only if the logic moves to MoonBit** — the host stays Rust, so these stay Rust |

### Why the host and the audit stay Rust

- **`crates/host`** is the capability provider: wasmtime 51 with `component-model-async` plus
  process groups, signals, `flock`, the subreaper sweep, user+PID namespaces and atomic rename
  (ADR 0002, 0004). `mizchi/wasmtime` is a minimal C-API bridge (`version()` and engine
  lifecycle, 0.1.7) — no component model, no async. `Milky2018/wasmoon` is much further along:
  interpreter + JIT, Component Model, WASI P2/0.3, "native Component Async JIT". But its own
  README says it "is primarily developed with AI assistance and has not been thoroughly audited.
  Do not use in production or security-sensitive environments" — and the host is the
  security-relevant runtime. It also has to match the async component semantics the five-import
  WIT relies on (stream/future, concurrent calls), resource limits and the OS layer. A
  replacement is a research project with a security review, not a dependency swap.
- **`crates/audit`** exists to verify the MoonBit gateway's hash-chained ledger in a second
  implementation (ADR 0022 exception b). `mooncrypt`/`x/crypto` can compute SHA-256 and HMAC,
  but moving the verifier into the same language as the writer removes the property it exists
  for.

### Why `limes-mcp` should not take an MCP SDK

The MCP path in this repository is a **stateless shim**: `limes-mcp` posts one JSON-RPC
`tools/call` (or `{"arguments":…}`) to the gateway's `POST /mcp/<server>/<tool>`, and the
gateway — deliberately — does not keep an MCP session, negotiate versions or parse SSE
([ADR 0015](adr/0015-lightweight-gateway.md)). Full SDKs (`colmugx/mcp` targets MCP 2026-07-28
with stateless per-request metadata; `moonbitstack/moonmcp` brings 18 packages) would either
need the gateway to become a stateful MCP endpoint or be used only for their types. A narrow
MoonBit client — stdlib `moonbitlang/core/async/http` plus `core/json`, or `moonfetch` /
`mttp` for a higher-level client — replaces `ureq` + `serde_json` and keeps the path thin.
That is a candidate for the next time `limes-mcp` is touched (exception c), not a task of its
own; the static build would still need `mooncc` and the binary would grow from 748 KB to a few
MB.

### The gateway TLS question

The gateway currently reaches HTTPS through OpenSSL via `dlopen("libssl.so.3")`, which is why
the image installs `libssl3` and why the host and musl artifacts are not interchangeable
(ADR 0003, 0015, `gateway/README.md`). `moonbitstack/moontls` is a pure-MoonBit TLS 1.2/1.3
client+server (no cryptography of its own: `mooncrypt` algorithms, `mooncred` certificate
validation, Mozilla roots), so it could remove that native dependency and the libc/OpenSSL
matching constraint. **But** the gateway is the credential boundary: ADR 0015 limits its TCB to
the MoonBit core runtime plus the redaction engine. Adding a TLS stack and 5+ transitive
packages is a credential-boundary decision, not a code cleanup. If the OpenSSL coupling becomes
a real deployment problem (new base image, cross-platform gateway, musl/glibc mismatch), the
right order is a superseding ADR first, then a spike with the existing TLS smoke
(`gateway/tests/tls_smoke.sh`) and the manufacturer's certificate validation. The same applies
to replacing the gateway's ~90-line `sha256_hex` with `mooncrypt`.

### The one cheap quality win: schema validation

The tool-manifest rules live in three hand-written copies: Rust `crates/tool-contract`, MoonBit
`forge/src/manifest.mbt`, and `console/core/artifacts.mbt` (plus the JSON Schema in
`schemas/tool-manifest.v1.json`, which is the stated truth). `moonbitstack/moonschema`
(draft-04 through v1, 4 output formats, deps: `moonjson`, `moondate`, `moonregex`, `moonurl`)
or `colmugx/json-schema` (2020-12, compile-once, 11k dl) could execute the schema in `forge`
and the console, making the schema authoritative instead of a third copy of the rules. Worth
doing when the manifest schema next changes or the copies drift; keep the Rust verifier's own
parser (exception d), and note that neither validator adds network or process capability. The
console's `GET /api/tools` validation of the `mcp_servers` row's `artifact` object is not covered
by the manifest schema (it is a DB registry shape, not a manifest) and would stay hand-written
unless a second schema is added.

## What the ecosystem could supply for capabilities not built yet

- **OCI / artifact distribution** (ADR 0019 deferred): `mizchi/oci_wasm` (66.9k dl, wasm package
  registry client), `oyjh0381/moonoci` (deterministic OCI layout builder/validator),
  `Hhsqoo/artifactdock` (OCI Distribution registry, 91 dl), `mizchi/wacon` (minimal OCI runtime
  for wasm). Useful if a later ADR takes the OCI profile; none is signed/audited.
- **Credential issuance** (roadmap "what is next" #2): `moonbitstack/mooncred` (JWT/JWK/X.509),
  `hustcer/ed25519` (pure MoonBit), `moontls` — building blocks if the platform side starts
  issuing short-lived credentials.
- **Observability**: `tonyfettes/xlog` (72.5k dl, one dependency), `moonbitstack/moonlog`,
  `moonbit-community/opentelemetry` — if the console or gateway needs structured logs/metrics.
- **Property tests**: `moonbitlang/quickcheck` (232.9k dl) for the parser/keeper invariants.
- **Kubernetes client**: `cxh04/kubemoon` (196 dl, dynamic client/controller runtime) — early.
  The console deliberately shells out to `kubectl` and pins its argv in the golden suite
  (`console/launcher/k8s.mbt`), so this is not a drop-in replacement.

Not applicable by design (the invariant forbids it): agent frameworks / memory layers such as
`mizchi/mnemo`, `eanzhao/pi-moonbit`, `totto2727/agent-sdk`, and LLM client frameworks
(`moonmuse` is already used at the edge, not in the loop or the gateway): the loop is pinned
bytes with five typed imports and no plugin API; memory is model-owned; the gateway is a raw
proxy ([ADR 0015](adr/0015-lightweight-gateway.md)).

## Revisit triggers

- **`Milky2018/wasmoon`** — if it gets a security audit and covers the async component semantics
  the WIT uses (stream/future, concurrent calls), resource limits and the OS facts, it becomes
  the candidate for a host prototype; the five-import kernel is the natural first test (it
  imports zero WASI). Until then, no.
- **`moonbitstack/moontls`** — if the OpenSSL/libc coupling breaks a deployment (base image,
  static musl build, a non-Linux host), open a superseding ADR for the gateway's TCB, then spike
  against `gateway/tests/tls_smoke.sh`.
- **`limes-mcp`** — next time it is touched (exception c), move it to a narrow MoonBit HTTP
  client; no MCP SDK unless the gateway adopts a standard MCP endpoint.
- **`toolhost`** — if the console ever needs to execute or verify artifacts itself, or a second
  artifact runtime appears, revisit exception (d) with `colmugx/mcp` + a schema validator.
- **`tools/limes-launcher`** — if the Windows/Kiri path becomes a shipped binary instead of a
  Node script, MoonBit native (with `proton_process`) can replace it.
- **Golden/fixture/test tooling** — `quickcheck` or a snapshot helper, only if a suite wants
  them; the golden harness is deliberately a plain Python + JSON store (ADR 0024).
