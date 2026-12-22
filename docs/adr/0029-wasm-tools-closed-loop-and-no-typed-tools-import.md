# ADR 0029 — The Wasm tools closed loop, and no typed `tools` import

Status: accepted
Date: 2026-12-20

## Context

The tool plane's pieces shipped on 2026-12-20 ([ADR 0017](0017-tool-artifacts-and-toolhost.md),
[ADR 0018](0018-toolhost-lifecycle.md)): `limes-forge` builds and tests a tool artifact,
`limes-toolhost` verifies and serves it as MCP, the console validates the operator registry and
serves artifact metadata at `GET /api/tools`, and the gateway proxies calls. The loop a model
and an operator actually walk was still operator-in-the-loop at every join: forge and toolhost
were in no shipped image, the `forge` capability grant the launcher passed had no meaning in the
host, there was no registration helper, the console read the registry only at startup, and the
local-first console did not wire an MCP registry at all.

[ADR 0028](0028-wasm-workloads-deferred-adopt-oss.md) deferred in-house Wasm **workloads** and
made the tool plane the active Wasm deliverable: M1 was the closed loop, and M2 was a typed
`tools` sixth import per [ADR 0014](0014-tools-capability.md) once its preconditions held.
On 2026-12-20 the project decided:

1. the builder path is the existing **`limes:code-moonbit` image**, which already carries the
   MoonBit toolchain — no separate builder image;
2. **all of M1** is done now (build path, toolhost service image, registration helper, console
   registry hot reload, local-first MCP wiring, end-to-end session test, docs);
3. **the typed `tools` sixth import is rejected** — "not a clean design". The constrained
   `limes-mcp` bridge stays the call path and the five-import contract stays final.

## Decision

### 1. Builder path: the `limes:code-moonbit` image

`deploy/container/Containerfile.code-moonbit` is the **builder image** for the tool loop: in
addition to the MoonBit toolchain and runtime, it copies the statically linked `limes-forge`
(`just forge-static`) and the static-musl `limes-toolhost` (`just toolhost-musl`) onto `PATH`.
It holds no provider or MCP key and no session data.

`limes-forge` remains a builder only ([ADR 0017](0017-tool-artifacts-and-toolhost.md) §3): it
builds, tests and writes the manifest, never executes a built tool as a service, publishes it
or holds a credential. The **`forge` capability grant is real but best-effort**: the host
refuses commands whose first token is `limes-forge` when `LIMES_ALLOW_FORGE` denies it
(`0`/`false`/`no`/`off`; unset stays allowed for bare CLI and legacy sessions, and the console
always sets it), with the same refusal shape as the shell grant. That check is a grant
statement, not a security boundary — a shell-enabled session can still build if it has a
builder; the image is the real gate. `schemas/session-capabilities.v1.json` already carries
`forge` (default off) and the console already accepts `allow_forge`.

### 2. Toolhost service image

`deploy/container/Containerfile.toolhost` (`just image-toolhost`, default
`limes-toolhost:dev`) packages the static-musl `limes-toolhost` with a runtime-only
`moonrun`, on a small Debian slim base, as user `1000:1000`, with no compiler, no registry and
no provider/MCP key. Its listen rule follows the network boundary:

- a host process binds `127.0.0.1:<port>`;
- a container on a private Compose/session network binds `0.0.0.0:<port>` inside that network
  and must be reachable only from the gateway — its `serve` executes artifacts, so it is never
  exposed on a public network.

The toolhost remains operator-managed ([ADR 0018](0018-toolhost-lifecycle.md)): the console
records/leases its URL and does not spawn or stop it.

### 3. `limes-toolhost register`: one operator helper

`limes-toolhost register <manifest...> --url <url> [--registry <file>] [--server <name>]
[--session <id>]... [--visibility shared|session] [--print]` turns one or more built
`dist/tool.manifest.json` files into operator registry entries:

- it loads and validates each manifest, verifies the entry is inside the manifest directory and
  its sha256 equals `wasmSha256` — a broken artifact is refused, never registered;
- it writes the `servers` entry (`name`, `url`, `auth_header: ""`, `credential`, `tools[]`,
  `artifact` identity + `visibility`) and merges the `sessions` allowlist for each `--session`,
  preserving other entries, other sessions and unknown top-level keys;
- one artifact per server entry; an existing entry is matched by artifact name, a server-name
  collision with a different artifact or legacy server is refused, duplicate artifact names are
  refused, and a re-run is idempotent;
- the write is atomic (temp file + rename in the same directory); `--print` prints the
  resulting server entry and writes nothing.

The console remains the registry owner, validator and catalog generator; `register` is a
convenience over the same file format, not a second registry. Artifact metadata still lives on
the MCP server entry ([ADR 0017](0017-tool-artifacts-and-toolhost.md) update, 2026-12-18).

### 4. Console registry hot reload

While the console runs, an MCP-touching request (`GET /api/tools`, `/internal/mcp/*`,
session catalog/policy) notices when `LIMES_MCP_CONFIG_FILE` changed on disk, re-reads and
validates the registry through the same loader, and on success replaces the in-memory state
and rewrites `<home>/mcp/catalog.json`. A malformed or invalid edit keeps the last good state
and leaves the catalog untouched; with no registry configured the state stays disabled. There
is no polling thread: the change is picked up on the next request. New artifacts and
allowlist changes therefore need no console restart — "register, then call" is a hot add; the
toolhost process itself is still started by the operator.

### 5. Local-first MCP wiring through the environment

`limes-console start` leaves other `LIMES_*` variables untouched and builds on the existing
env flow: `LIMES_MCP_CONFIG_FILE`, `LIMES_MCP_SECRETS_DIR`, `LIMES_MCP_INTERNAL_TOKEN` and
`LIMES_LAUNCHER_MCP_INTERNAL_URL` configure the console's MCP state, the catalog at
`<home>/mcp/catalog.json`, the gateway's console internal URL/token and lease, and the agent's
`LIMES_MCP_CATALOG=/state/mcp/catalog.json`, `LIMES_MCP_SESSION_TOKEN`, `LIMES_ALLOW_SHELL`,
`LIMES_ALLOW_FORGE` and `LIMES_TOOL_GRANTS`. The one operator requirement is a
**container-reachable console listen address**: `setup --listen <ip>:<port>` (or
`LIMES_CONSOLE_LISTEN` under `serve`) and `LIMES_LAUNCHER_MCP_INTERNAL_URL` must match, because
the gateway runs inside the session's container network. The same variables work under
`serve`, Compose and Kubernetes.

### 6. End-to-end test

`tests/tool_loop_tests.sh` walks the user's scenario offline: session A (shell on,
`LIMES_ALLOW_FORGE=1`) writes, builds and tests a tool; the operator registers it with
`limes-toolhost register` and serves it with `limes-toolhost serve`; the console serves the
registry and rewrites the catalog; session B (tool-first: `LIMES_ALLOW_SHELL=0`,
`LIMES_ALLOW_FORGE=0`) lists and calls the tool through `limes-mcp`, gets the tool result in
its transcript and the `mcp:<server>/<tool>` ledger line, and has an arbitrary command refused.
The suite also pins the forge refusal and hot-add. It is wired into `just check`.

### 7. No typed `tools` import; the five imports stay final

The typed `tools` capability proposed in [ADR 0014](0014-tools-capability.md) is **rejected**.
The `limes-mcp` bridge already carries the protocol over a capability the model has (a
constrained command), and a sixth import would:

- duplicate the registry, tool schema and per-session allowlist policy inside the host and the
  guest, creating two sources of truth for what a tool is;
- enlarge the guest's capability surface for no new user-visible capability — list, describe
  and call already work through the bridge;
- make every harness rebuild and import audit hostage to MCP protocol evolution.

The bridge's real limits are accepted and stated rather than fixed with a sixth import: each
call is one shell + CLI round trip (one command the model runs), and it needs the gateway to be
reachable from where the command runs. In the current local/Compose/Kiri deployments the
gateway shares the agent's network namespace, so that holds; a structurally separated sandbox
still needs the broker deferred in [limitations](../limitations.md). The five-import contract
(`work`, `control`, `memory`, `llm`, `state`; zero WASI) is final, and `just check-imports`
remains the gate. [ADR 0017](0017-tool-artifacts-and-toolhost.md)'s "eventually needs a sixth
import" and [ADR 0028](0028-wasm-workloads-deferred-adopt-oss.md)'s M2 are no longer planned.

## Consequences

- **The loop is closed with an operator publish step:** build → test → serve → register →
  discover → call → reuse works end to end with the shipped images and helpers; publishing to
  other sessions is still an operator action ([ADR 0017](0017-tool-artifacts-and-toolhost.md)
  §4), not something the model does on its own.
- **No typed tools capability:** the host never speaks MCP and no sixth import is added; the
  call path stays `limes-mcp` → gateway → toolhost, with one command round trip per call.
- **The builder is tied to `limes:code-moonbit`:** a session builds a tool only where that image
  (forge + toolhost + MoonBit toolchain) is the agent environment; the default `limes:dev`
  image has neither forge nor the toolchain.
- **The toolhost is operator-managed:** its lifetime, reachable address and artifact list are
  the operator's; the console records and leases URLs but never starts a toolhost.
- **Local-first MCP needs operator configuration:** a reachable console listen address, the
  four `LIMES_MCP_*`/`LIMES_LAUNCHER_MCP_INTERNAL_URL` variables and a shared internal token;
  with them unset the console runs with MCP disabled, exactly as before.
- **Registry edits are hot, but a bad edit is ignored rather than surfaced as a new state:** the
  last good registry stays in force until the file validates again.
- **Deferred, not silently in scope:** a public marketplace, OCI publication/signing
  ([ADR 0019](0019-oci-artifact-distribution.md)), per-session toolhost sidecars
  ([ADR 0018](0018-toolhost-lifecycle.md)), OAuth refresh custody and a stateful SSE client
  ([mcp.md](../mcp.md)), and in-house Wasm workloads ([ADR 0028](0028-wasm-workloads-deferred-adopt-oss.md)).
- **`forge` is best-effort:** the host check refuses direct `limes-forge` commands for a
  session whose grant is off, but a shell-enabled session with forge in its image is the real
  boundary; the image, not the grant, is what a deployment should rely on.

## Update (2026-12-20): local MCP wiring in the containerized console

The §5 local-first MCP wiring moves into the containerized console
([ADR 0030](0030-containerized-console-and-socket-launcher.md)) and is now the same recipe in
every deployment shape:

- the console container runs on `limes-console-net` as `limes-console`; the registry file is
  mounted read-only at `/mcp/registry.json` (`LIMES_MCP_CONFIG_FILE`) and per-server
  secrets at `/mcp/secrets` (`LIMES_MCP_SECRETS_DIR`), both outside the state home;
- the launcher URL is the console's network name, `http://limes-console:18991`
  (`LIMES_LAUNCHER_MCP_INTERNAL_URL`), with `LIMES_MCP_INTERNAL_TOKEN`; the gateway reaches
  it on the shared network and provider leasing is inferred when both are set;
- the toolhost is an operator-managed container on `limes-console-net`; the registry URL is
  `http://limes-toolhost:19876/mcp` as the gateway sees it (or a Service name on K8s); hot
  reload and the operator-managed lifecycle are unchanged;
- `LIMES_MCP_CATALOG=/state/mcp/catalog.json` and `LIMES_MCP_SESSION_TOKEN` still reach the
  agent; the registry/secrets directory never enters the agent container.

Everything else in this ADR — the no-typed-`tools` decision, the builder image, the
operator-in-the-loop publish step, and the limits of the `limes-mcp` bridge — stands.

## Update (2026-12-21): file sessions are shell sessions

The console's session file I/O — sources, the copy-on-write workspace and artifacts
([ADR 0031](0031-session-file-io-sources-workspace-artifacts.md)) — keeps this decision
unchanged: there is still no typed `tools` or `files` import, the five imports stay final, and
files are read and written through `work.execute` (`bash -lc`). A file session is therefore a
shell session (`allow_shell: true`), the launcher's capability grant now records
`fsWrite = allow_shell` ([ADR 0017](0017-tool-artifacts-and-toolhost.md) update), and a
tool-first session still reaches only the constrained `limes-mcp` bridge. The `/mcp` surface,
registry hot reload and operator-managed toolhost lifecycle are unchanged.

## Update (2026-12-22): model-proposed tools (ADR 0033, Phase 1)

[ADR 0033](0033-model-proposed-tool-sedimentation.md) adds Phase 1 model-proposed tool
sedimentation and supersedes the operator-publish step as the only way a tool enters the
plane. A model in a builder session can explicitly call `tool.propose` — an MCP tool on the
console-synthesized `limes_control` server, reached through the existing
`limes-mcp → gateway → console` path, not a WIT import or a `reusable` flag on ordinary tool
calls — with a `manifest_path` under its session work copy. The console validates the
manifest/Wasm and copies them to host-owned `<home>/tools/`; empty-permission pure-compute
tools auto-activate (session scope by default; operator policy `LIMES_TOOL_AUTO_GLOBAL=1`
allows shared), while any tool requesting `fs`/`net`/`env`/`process` stays pending until the
operator grants the requested capabilities through `POST /api/tool-proposals/{id}/grant`. The
operator can also reject a pending proposal or revoke an active tool. The operator's action
is a capability/safety grant, not a judgment on whether the abstraction is worth keeping.

What remains as before: no typed `tools` import; the five imports are final; `limes-mcp` is
the call path; only `limes:code-moonbit` builds tools; the toolhost is operator-managed and
holds no key, compiler or DB. What changes in Phase 1: the operator pre-provisions the
toolhost **once** with `limes-toolhost serve --tools-dir <home>/tools/active`, and it serves
each active tool at `/mcp/<name>` and hot-reloads that directory; the console owns `console.db`
schema v4 (tools, builds, grants, control events; [ADR 0032
update](0032-sqlite-wal-control-plane-store.md)) and is its only writer — the toolhost never
reads or writes it. `limes-toolhost register` and the operator registry file remain for
external MCP servers and manual operator toolhost artifacts; the reserved names
`limes_control` and `limes_tool_*` are rejected there. Phase 1 has no auto-capture or
capability-gap counter, no implicit `reusable` flag, no auto-deopt or executor routing, no
workspace tools, no per-capability narrowing and no per-session toolhost sidecar. There is no
operator-registry UI; the v0.19.1 **Proposals** view covers model-proposed DB tools over the
same operator API (facts and grant/reject/revoke only). The operator API, env, catalogs,
limits and the Freehand check are in
[ADR 0033](0033-model-proposed-tool-sedimentation.md) and [mcp.md](../mcp.md).
