# ADR 0017 — Tool artifacts, the toolhost, and the default capability profile

Status: accepted; §5's typed `tools` target withdrawn by
[ADR 0029](0029-wasm-tools-closed-loop-and-no-typed-tools-import.md) (no sixth import; the
constrained MCP bridge stays the call path)
Date: 2026-12-20

## Context

Limes is a lightweight, growable agent runtime. "Growable" must mean that skills,
tools and connectors accumulate outside the kernel loop, not that the kernel,
host, console or gateway grow a new policy engine. The existing MCP path is
useful for composed code work, but it assumes a shell. A business session that
should not have arbitrary shell needs a structured tool path and a least-privilege
default.

The market survey also showed the useful split: consumer products expose
connectors, low-code actions and curated tools; the runtime underneath enforces
OAuth, allowlists, digests and sandboxing. Limes should supply that runtime
contract, not a marketplace.

## Decision

### 1. Default capabilities are tool-first

A session carries an operator-granted capability document
(`schemas/session-capabilities.v1.json`). The default is:

```json
{
  "tools": true,
  "shell": false,
  "forge": false,
  "fsRead": true,
  "fsWrite": false,
  "network": false,
  "subagents": false
}
```

`shell` is a deliberate privilege escalation. It is selected at launch by the
operator or user (`--allow-shell` or the console's advanced control), recorded in
the session, shown to the model in its settings/prompt, and immutable for the
life of the session. The model cannot request or grant it. If a task needs a
different capability set, that is a new/resumed session under an explicit
operator decision, not an in-loop approval.

This is environment policy, not a harness preset. The model still decides what
to do, which tools to call, in what order, and when to stop.

### 2. Tool artifacts are the unit of growth

A tool is a directory:

```text
tool-name/
  tool.json              # source config: name/version/description/schema/permissions
  src/main.mbtx          # source (or another entry named by tool.json)
  dist/tool.wasm         # forge output
  dist/tool.manifest.json
```

`tool.manifest.json` is versioned (`schemaVersion: 1`) and records at least:

- name, version, description;
- entry (`tool.wasm`), runtime (`moonrun-v1`);
- `inputSchema`;
- requested `fs`/`net`/`env`/`process` permissions;
- `sourceSha256`, `wasmSha256`;
- builder versions.

The requested permissions are not a grant. The effective policy is the
intersection of the manifest request, the operator/console policy, the session
tool allowlist, and the runtime policy. Omitted domains deny by default.

The first ABI is intentionally small: one JSON object on stdin, one JSON object
on stdout, diagnostics on stderr, non-zero exit for failure. A tool does not
implement MCP itself; the toolhost is the single MCP adapter.

### 3. Forge and toolhost are separate trust boundaries

`limes-forge` is a builder. It runs in a builder sandbox with the MoonBit
toolchain, builds `.mbtx` to Wasm, computes digests and writes the manifest. It
never executes a built tool, publishes it, or holds provider/MCP credentials.

`limes-toolhost` is a minimal runner. It loads a manifest and Wasm entry, verifies
the digest, translates requested permissions into a moonrun policy, executes with
timeout/output limits, and exposes the artifact as one MCP tool over stdio or a
loopback HTTP JSON-RPC endpoint. It has no compiler, no registry and no
long-lived credentials.

Builder and runner must not share a process merely because they share the tool
manifest contract. They may share a small contract crate.

### 4. Console owns distribution; gateway owns credentials

The console records artifact metadata (name, version, digest, schema, requested
permissions, visibility) and a per-session tool allowlist. It does not execute
tools. The gateway continues to hold provider/MCP credentials and proxy calls.
The toolhost never receives provider/MCP keys.

Cross-session publication is an operator action. A model may create a
session-local artifact and ask for it to be promoted; it cannot publish to other
agents by itself. The v1 registration path intentionally reuses the existing
operator MCP registry: one `limes-toolhost serve` process per artifact is
registered as one MCP server, so the registry's existing `sessions` map is the
per-session tool allowlist. No second tool registry or marketplace is created.

### 5. Tool-first model interface

The target is a typed `tools` capability:

```wit
interface tools {
  list: func() -> list<tool-descriptor>
  describe: func(name: string) -> option<tool-schema>
  call: func(name: string, arguments: string) -> tool-result
}
```

This is a sixth import and therefore a contract revision; it needs the full
harness rebuild and import audit. Until it lands, a tool-first session may use a
constrained MCP CLI bridge: with `shell: false`, the host permits only a
`limes-mcp` invocation and rejects shell metacharacters, arbitrary binaries and
background shell work. This is not a typed tool API and is not a substitute for
ADR 0014, but it lets the default session exercise the existing catalog without
granting a general shell. The prompt/settings must eventually be driven by the
typed capability; the bridge is an explicit transition, not the final design.

The tool interface must remain a capability, not a policy: list/describe do not
select, call executes only the model-named tool, and the host does not
auto-chain, auto-publish or add an approval step.

## Consequences

- A tool artifact can be rebuilt, tested and audited without changing the
  kernel loop.
- The builder image can be large while the runtime image stays small.
- The console gains artifact metadata/allowlist, not an execution path.
- The kernel and all harnesses eventually need a sixth import; the old five-import
  invariant is no longer silent.
- `moonrun` policy is defense in depth, not a replacement for the container and
  gateway boundary.

## Out of scope

- OCI publication and signing are deferred; v1 distributes an artifact by digest
  through the operator MCP registry, and a later ADR will decide whether OCI/Sigstore
  is needed.
- A public tool marketplace.
- Automatic tool generation or publication.
- Per-command approval inside the loop.
- A scheduler or durable workflow engine.
- Replacing the existing shell profile for programming tasks.

## Update (2026-12-18): artifact metadata lives on the MCP server entry

§4's "console records artifact metadata" is now implemented in the console without a
second registry: the metadata is operator-supplied from the artifact's
`tool.manifest.json` and attached as an optional `artifact` object on an MCP server entry
in the same registry. Its fields mirror the manifest identity — name, version,
description, runtime, `inputSchema`, permissions, `sourceSha256`, `wasmSha256` and
`visibility` — and the existing `sessions` map remains the per-session tool allowlist. A
malformed `artifact` fails the registry load like any other malformed entry; a server
without one stays a plain MCP server.

`visibility: "shared"` keeps the default rule that no `sessions` entry means every
session, while `visibility: "session"` makes an entry required (no entry means nobody).
The effective artifact list and allowlist are served read-only at `GET /api/tools` behind
the operator bearer token; the response never contains credentials, server URLs or secret
paths. The console still does not execute tools or spawn `limes-toolhost`: that remains
operator-managed per [ADR 0018](0018-toolhost-lifecycle.md).

## Update (2026-12-20): the closed loop ships; no sixth import

**§5's typed `tools` target is withdrawn, and there is no sixth import.** The project rejected
the typed capability as not a clean design ([ADR 0029](0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)):
the constrained `limes-mcp` bridge is the chosen call path, the five-import contract stays
final, and the "eventually need a sixth import" consequence above is no longer planned. The
bridge keeps the tool-first rules recorded in §5: with `shell: false` the host permits only a
`limes-mcp` invocation and rejects metacharacters, arbitrary binaries and background shell
work; list/describe select nothing, call executes only the model-named tool, and the host
does not auto-chain, auto-publish or add an approval step.

**M1 — the operator-in-the-loop closed loop — shipped on 2026-12-20:**

- the builder path is the `limes:code-moonbit` image (`limes-forge`, `limes-toolhost` and the
  MoonBit toolchain, no key, no session data); the `forge` capability grant is enforced
  best-effort for direct `limes-forge` commands (`LIMES_ALLOW_FORGE`; the image is the real
  gate);
- a toolhost service image (`Containerfile.toolhost`, `just image-toolhost`) carries the
  static toolhost plus `moonrun`, no compiler and no key; a host process binds loopback and a
  container on a private Compose/session network binds inside it, reachable only from the
  gateway (see the [ADR 0018](0018-toolhost-lifecycle.md) update);
- `limes-toolhost register` turns a manifest into the registry entry and allowlist (digest
  checked, idempotent, atomic, `--print` to preview), replacing hand-copying manifest fields;
- the console hot-reloads `LIMES_MCP_CONFIG_FILE` on the next MCP-touching request, rewriting
  `<home>/mcp/catalog.json` on success and keeping the last good state on an invalid edit;
- the local-first console wires MCP through `LIMES_MCP_CONFIG_FILE`,
  `LIMES_MCP_SECRETS_DIR`, `LIMES_MCP_INTERNAL_TOKEN` and `LIMES_LAUNCHER_MCP_INTERNAL_URL`
  plus a container-reachable listen address;
- `tests/tool_loop_tests.sh` runs the end-to-end session scenario in `just check`.

The console still does not execute tools or spawn a toolhost; the operator serves the
toolhost and registers the artifact. `register` is a helper over the same registry file, and
the console remains its validator and the catalog's generator. Details and limits are in
[ADR 0029](0029-wasm-tools-closed-loop-and-no-typed-tools-import.md) and
[mcp.md](../mcp.md).

## Update (2026-12-20): the toolhost's local network is `limes-console-net`

The console and the session containers now share the private `limes-console-net` network in
every single-host deployment ([ADR 0030](0030-containerized-console-and-socket-launcher.md)),
whether they run under Docker, Podman or Kiri. The operator-run toolhost container joins
that same network and binds `0.0.0.0:19876` inside it; the registry URL is the network name
(`http://limes-toolhost:19876/mcp`), and the registry file is mounted into the console
container (`LIMES_MCP_CONFIG_FILE` on the host → `/mcp/registry.json`, secrets
`LIMES_MCP_SECRETS_DIR` → `/mcp/secrets`). Hot reload, the operator-managed lifecycle
([ADR 0018](0018-toolhost-lifecycle.md)) and the rule that the toolhost is never published on
a public interface stand. On Kubernetes the same arrangement uses Service names; the toolhost
image and the builder image are unchanged.

## Update (2026-12-21): `fsRead`/`fsWrite` are aligned with the shell grant

§1's default capability document listed `fsRead: true`, `fsWrite: false`, but the host
enforced only `shell`/`forge`, so a shell-granted session could write its workspace while its
recorded grant said `fsWrite: false`. The launcher now sets **`fsWrite = allow_shell`** (with
`fsRead: true` unchanged) when it builds `LIMES_TOOL_GRANTS`, so the capability document
matches what a session can actually do. The default tool-first session (`allow_shell: false`)
still records `fsWrite: false`, so the existing golden launcher cases are unchanged.

There is still no typed file API: **shell is the workspace read/write mechanism**. File
sessions (uploaded sources under `sources/`, `outputs/` deliverables, pinned artifacts)
therefore require `allow_shell: true`; a tool-first session (`shell: false`) cannot read
sources through the five imports, and a create with sources is refused with 400 naming the
grant. Write access is safe by construction because it targets the ephemeral copy, not the
seed or a host folder. [ADR 0031](0031-session-file-io-sources-workspace-artifacts.md) records
the session file I/O model (sources, working copy, `outputs/` + pin, safe previews, limits,
K8s shared storage). The five imports, the no-`tools`-import decision and the tool-first
bridge rules above stand unchanged.

## Update (2026-12-21): shell consent for file sessions is explicit (P0.1)

Attaching files no longer auto-selects or locks the console's **Run commands** toggle: the
person ticks it themselves, Create is blocked with a hint until they do, and removing the
last file resets it to off. The API still refuses a create with `sources` when
`allow_shell` is false (400 naming the grant), so shell remains an explicit person grant —
never a side effect of attaching a file. The `fsRead`/`fsWrite` alignment and the
five-import/no-`tools` rules above are unchanged; [ADR 0031](0031-session-file-io-sources-workspace-artifacts.md)
records the P0.1 host-owned `files/` layout (host file facts are not in the agent-writable
session record) and the durable Freehand check.

## Update (2026-12-21): file-facts metadata in `console.db` (Phase 1 of ADR 0032)

The grants and the five-import/no-`tools` decisions above are unchanged. The host-owned
file-facts metadata that ADR 0031/P0.1 described (`sources.json`, `artifacts.json`) now lives
in `<home>/console.db` (`file_sessions`, `sources`, `artifacts`) per Phase 1 of
[ADR 0032](0032-sqlite-wal-control-plane-store.md); artifact snapshots and the seed remain
files. The DB is host-owned and outside the agent's write reach, so the P0.1 "host facts are
host-owned" rule and the shell requirement (`allow_shell: true`; explicit Run commands
consent) stand. `console/db` is the deliberate sixth console package; the five guest imports
and the tool bridge are untouched.
