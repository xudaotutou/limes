# ADR 0010 — The console is rewritten in MoonBit on MoonBack

Status: accepted
Date: 2026-12-16

Update (2026-12-16, cutover): the cutover landed — the Rust console is deleted, `just console*`
and the console Containerfiles build `console/`, and CI and release run the loopback smoke and
the golden contract suite against `console/tests/golden/`. The decisions below are unchanged.

Update (2026-12-16, single-operator): the multi-user layer documented here and in the earlier
Rust console was removed — `LIMES_CONSOLE_AUTH` with header/proxy-secret and HS256-JWT modes,
JWKS/issuer/audience/admin-role settings, the 32-byte JWT secret floor, owner-based 404 hiding
and administrator-only retention endpoints. The console now has one shared bearer token
(`LIMES_CONSOLE_TOKEN`) and an optional operator label (`LIMES_CONSOLE_TOKEN_USER`, default
`operator`); owner fields remain as single-operator attribution, quotas apply to the
operator, and retention report/prune are open to the authenticated token holder. The module
map's `core/` entry and the JWT decision below are historical; the rest of this ADR (MoonBit
rewrite, MoonBack boundary, home/config split, session readers, signal handling) stands. See
[ADR 0011](0011-single-operator-console.md).

Update (2026-12-20, containerized console): the console server runs in a container in every
deployment shape. The host-native local-first note above — `limes-console start` serving in
the host process — is superseded: `setup` and `start` now bootstrap the console container and
sessions are created through the socket launcher on a single host or the Kubernetes API on a
cluster. `serve` is the in-container server entry; the legacy host-CLI launcher stays for
compatibility only. The single shared image is `limes-console:dev`, with
`limes-console-kiri:dev` as an optional no-`kubectl` slim image. The MoonBit rewrite, MoonBack
boundary, home/config split, session readers and signal handling stand. See
[ADR 0030](0030-containerized-console-and-socket-launcher.md).

## Context

The control plane and browser API is the last large Rust component in a tree whose
agent loop, credential gateway and browser UI are MoonBit. The Rust console
(`crates/console`: Axum + tokio + serde, ~10k lines of implementation and ~7.5k
lines of tests) duplicates parsing and configuration logic the rest of the project
already has or can express in MoonBit, and keeps a second static musl build chain
alive. The host, the session reader and the CLI stay Rust; the console is the one
piece that can move without changing the runtime boundary.

The options considered:

| option | trade-off |
|---|---|
| keep the Rust console | no new framework risk, but two languages and two build/test ecosystems for one control plane |
| `moonbitstack/moonapi` or `mizchi/mars` | richer middleware/OpenAPI, but heavier dependency trees, older async compatibility or extra surfaces (`/docs`, MCP) and their own auth/ownership decisions for a fixed ten-route API |
| hand-rolled `core/async/http` routing | no framework dependency, but middleware, typed request/response, graceful shutdown and WebSocket handling would be rewritten and tested from scratch |
| **MoonBack 0.9.0** | official, Apache-2.0, zero external dependencies, already on `core/async`, with routing, middleware, typed helpers and graceful shutdown |

The approved plan is to rewrite **only the console**. `limes` (Rust host),
`crates/session` and the gateway stay where they are.

## Decision

**The console is a MoonBit module (`console/`) built on
`moonbitlang/moonback@0.9.0`; the Rust console is kept in-tree as a behaviour
oracle during the port and removed at cutover.**

```
console/
  moon.mod        limes/console, native, moonback@0.9.0 + moonbitlang/x@0.5.9
  src/            executable: config/banner/listener/signals, setup/start/serve
  server/         the only package that imports MoonBack: routing, auth middleware,
                  static files, bounded bodies, JSON responses
  core/           config, ids, auth modes, HS256 JWT, audit, quota, retention
  launcher/       local runtime profiles (podman/docker/kiri), K8s, launch records, probes
  session/        MoonBit session reader (meta/transcript/timeline/tasks/exec/human/stop)
  tests/          black-box parity harness against the Rust oracle, fixtures, fake runtimes
```

`console/server` is the framework boundary: MoonBack's pre-1.0 API stops there, so
an upgrade touches one package and the auth/launcher/session logic stays testable
without a socket. MoonBit's `core/async` is still experimental, so the pin lives in
`console/moon.mod` and CI installs a pinned MoonBit toolchain.

The contract is unchanged from [ADR 0006](0006-console-control-plane.md) and the
Rust console's tests: the same routes, JSON fields, error shapes and status
codes; the same `LIMES_*` variables; the same session files; the same security
invariants (no provider key in the agent or logs; the console may own the provider registry
and lease it per ADR 0016, token generated and printed once at start and never persisted,
ownership hidden as 404, constant-time token and signature comparison, SIGUSR1 soft stop,
allow-listed writes).

Decisions folded into this port:

- **`LIMES_HOME` defaults to `~/.limes`** (`%USERPROFILE%\.limes` on Windows),
  not `./.limes`; the Rust host, `limes-session`, the console and the new
  `setup/start` flow share it. A deployment that relied on the old relative
  default moves the directory or sets `LIMES_HOME`.
- **JWT** stays HS256 with a **32-byte minimum** secret (RFC 7518), uses
  `moonbitlang/x/jwt` as the primary verifier with `x/crypto` HMAC and a
  deterministic Rust-compatible fallback for tokens/behaviours x/jwt cannot
  express (padded base64url, malformed optional claims, explicit clock tests).
  The Rust oracle's 16-byte floor is an intentional divergence until the Rust
  console is deleted.
- **`LIMES_LAUNCHER=kiri|docker`** are aliases for `local` with a runtime profile
  (`podman` remains the default); `LIMES_LAUNCHER_USER`,
  `LIMES_LAUNCHER_SELINUX`, `LIMES_LAUNCHER_PULL` are additive knobs.
- **A redacted, local-first CLI**: `limes-console setup` writes
  `~/.config/limes/config.json` and a 0600 `provider.key`, probes the runtime and
  image, and discovers the built UI; `limes-console start` prints the actual home
  and a freshly generated token once and serves; `limes-console serve` is the
  env-driven deployment mode the containers and K8s use. Config dir/key are
  refused inside `$LIMES_HOME`.
- **Two session readers during the transition**: `limes-session` still serves
  the CLI and the oracle; `console/session` serves the console. The black-box
  harness and shared fixtures are the conformance gate; unifying them is future
  work, not a silent rewrite of the CLI.
- **Signal handling** uses a tiny native shim for SIGINT/SIGTERM because the
  installed MoonBit runtime's global cancellation handler did not deliver
  `SIGTERM` reliably on Linux; the watcher cancels the serving task group and
  MoonBack drains connections. The same shim covers Windows console control
  events. SIGUSR1 soft stop has its own small native helper in
  `console/session`.

## Alternatives and why they lost

- **`moonapi` / `mars`**: evaluated and rejected as the default. They bring
  dependency/async-generation risk and a larger surface than the ten fixed routes
  need; if their server model is preferred later, swapping the adapter under
  `console/server` is the intended seam.
- **Keeping Rust forever**: cheaper today, but leaves a second static build chain
  and a second config/session implementation for one control plane.
- **Moving the host/CLI too**: out of scope; the runtime boundary, wasmtime and
  the sandbox/executor SPI are not console concerns.

## Consequences

- MoonBack 0.9.0 is pre-1.0; a version bump can require adapter changes. The
  version is pinned and the dependency is confined to `console/server`.
- The MoonBit console's package tests, black-box parity harness (Rust oracle) and
  the shell suites are all wired through `just`; CI runs the same commands.
- The removed Rust console's tests move to the MoonBit packages and the parity
  harness; the `just check` and MoonBit test counts are re-measured at cutover.
- Real Kiri/Docker/K8s smoke cannot run in every environment; the fake runtime
  and pure argv/label/rollback tests are the offline contract, with real-runtime
  checks recorded in [docs/limitations.md](../../docs/limitations.md) and the
  local-first guide.
