# MCP — external tools through the credential gateway

Status: Phase 2 partial. The console owns the MCP registry and per-server secret files; a
per-session gateway verifies a session capability token, leases a credential from the console,
and proxies standard MCP JSON-RPC. The legacy Phase 1 environment-key relay remains as a
compatibility path. Model-proposed tools ([ADR 0033](adr/0033-model-proposed-tool-sedimentation.md),
Phase 1) add a console-synthesized `limes_control` server and DB-backed active tools to the
same catalog/lease path; the toolhost stays DB-free. OAuth refresh-token custody and true
streaming are still pending.

The host does **not** speak MCP; the model reaches external tools the same way it reaches a
compiler: with a command. The client library is reusable. A typed host tool import is **not
planned**: the constrained `limes-mcp` bridge is the chosen call path and the five-import
contract stays final ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md);
[ADR 0014](adr/0014-tools-capability.md) is rejected).

The design goal is the one from ADR 0003, applied to a second credential class. An MCP server
needs a token. If that token were in the sandbox's environment, a model command could read it.
So the token lives in the gateway — the process that injects leased provider/MCP credentials
and never runs a command — and the sandbox gets a client that knows only a name.

```
agent container (uid 1000, no key)                gateway container (--network=container:agent)
  bash -lc "limes-mcp call github search_code ..."
       |
       | POST 127.0.0.1:18990/mcp/github/search_code      (no credential)
       | body {"jsonrpc":"2.0",...,"params":{"name","arguments"}}
       v
  limes-llm-gateway  --- reads LIMES_MCP_GITHUB_URL / _KEY(_FILE) from its own env
       |              --- wraps/validates one JSON-RPC tools/call
       |              --- adds Authorization: Bearer <key>
       |              --- appends one ledger line (model = mcp:github/search_code)
       v
  https://api.githubcopilot.com/mcp/        (upstream MCP server, Streamable HTTP / JSON)
```

Two surfaces exist:

| surface | who reads it | where |
|---|---|---|
| the catalog | the model (`cat`/`limes-mcp list`) | per-session `/state/mcp/catalogs/<session>.json` or the global `/mcp/catalog.json` (read-only, `$LIMES_MCP_CATALOG`) |
| the credentials | the gateway only | gateway environment, `LIMES_MCP_<SERVER>_*` |

## The catalog

One JSON file per consumer, mounted read-only and named by `$LIMES_MCP_CATALOG` (default
`/mcp/catalog.json`):

```json
{
  "servers": [
    {
      "name": "github",
      "url": "https://api.githubcopilot.com/mcp/",
      "tools": [
        {"name": "search_code", "description": "Search code across repositories"},
        {"name": "get_file_contents", "description": "Read one file"}
      ]
    }
  ]
}
```

- `name` is the key for everything else: the gateway's variables and the ledger both derive
  from it. `LIMES_MCP_` + name uppercased with every non-alphanumeric character folded to
  `_` (`my-server.v2` → `LIMES_MCP_MY_SERVER_V2_URL`).
- `url` is informational for the model. The gateway forwards to the URL in its own
  environment; keep the two in step, but only the gateway's copy is trusted.
- `tools` is discovery data: names, descriptions, and `inputSchema` when the entry supplies it
  (the console-generated catalog includes it; a hand-written catalog may omit it). The
  gateway's per-session policy remains authoritative.
- A missing or unreadable catalog is not fatal: `limes-mcp` exits non-zero with a message that
  names the variable to fix, and a run that never uses tools is unchanged.
- `deploy/mcp/catalog.json` ships with `{"servers": []}`. An empty catalog means "no external
  tools", which is the safe default.

**Per-session catalogs and the merged control.** The console writes a per-session catalog to
`<home>/mcp/catalogs/<session>.json` before a session launches and points the agent's
`LIMES_MCP_CATALOG` at it; `<home>/mcp/catalog.json` remains the global default/compat file.
The effective control merges three sources: the operator registry (external MCP servers and
manually registered toolhost artifacts), active DB tools (each a server `limes_tool_<name>`
at `<LIMES_TOOLHOST_URL>/mcp/<name>`), and the console-synthesized `limes_control` server
(when proposals are enabled and the console knows its own URL). DB tools are governed by
their own `session`/`shared` scope, not the registry `sessions` map. Operator registry
entries may not use the reserved names `limes_control` or `limes_tool_*`; that is a
registry-load error. Catalog entries remain discovery data; the gateway's per-session
lease/policy is authoritative. See [Model-proposed tools](#model-proposed-tools-adr-0033-phase-1).

The catalogs are rewritten whenever the effective control changes (registry reload, tool
activation/grant/reject/revoke, startup where practical); a session's file appears before its
container launches and includes only the servers and tools allowed to that session.

## `limes-mcp`

A small static Rust binary (`crates/mcp/`, `just mcp-musl`) that runs **inside the sandbox**. It
holds no credential and has no network route except loopback.

```sh
limes-mcp list              # servers and tools, human readable
limes-mcp list --json       # the catalog document, machine readable
limes-mcp call github search_code '{"query": "fn main"}'
limes-mcp call public ping  # arguments default to {}
limes-mcp call limes_tools hello_tool '{}' --idempotency-key call-1
limes-mcp call limes_control tool.propose '{"manifest_path":"dist/tool.manifest.json"}'
```

- It first checks the catalog: an unknown server or tool is a local error listing what does
  exist, before any HTTP happens.
- Then it POSTs to `http://127.0.0.1:$LIMES_GATEWAY_PORT/mcp/<server>/<tool>` (default port
  18990; if the port is not set, the host:port of `$LIMES_API_BASE` is used). No
  `Authorization` header is sent — there is nothing to send.
- `--idempotency-key <key>` adds `params.idempotency_key` to the JSON-RPC
  `tools/call`. The gateway preserves it when rebuilding the upstream envelope; the
  Limes toolhost stores started/succeeded/failed/unknown and never auto-retries an
  unknown outcome. Other MCP servers may ignore the extension.
- The response body is printed byte for byte. A JSON-RPC `error` object is reported as an
  error (non-zero exit) instead of being printed as if it were tool output.
- A failed or slow call is a clear sentence: the gateway's own error message, "cannot reach
  the MCP gateway ... (is the credential gateway running?)", or "timed out ... raise
  LIMES_MCP_TIMEOUT_MS".

Environment it understands:

| variable | default | meaning |
|---|---|---|
| `LIMES_MCP_CATALOG` | `/mcp/catalog.json` | catalog path |
| `LIMES_GATEWAY_PORT` | `18990` | gateway port on 127.0.0.1 |
| `LIMES_API_BASE` | — | used for host:port when `LIMES_GATEWAY_PORT` is unset |
| `LIMES_MCP_TIMEOUT_MS` | `60000` | per-call timeout |

If `LIMES_MCP_<SERVER>_KEY`/`_KEY_FILE` is somehow visible in the client's own environment, it
prints a warning (the variable's **name** only, never its value): that is a deployment bug the
gateway design exists to prevent.

## Local Wasm tools (`limes-toolhost`)

A local artifact server is optional and sits behind the same gateway. It has two serving
modes:

- **Manual/operator mode:** `limes-toolhost serve <manifest...> --listen 127.0.0.1:PORT`
  serves the named artifacts at `/mcp`; register that URL as one MCP server in the operator
  registry. The simple deployment starts with one artifact per process. The registry's
  `sessions` map is then the per-session tool allowlist; the entry may also carry the
  optional `artifact` metadata described below.
- **Directory mode (model-proposed tools):** `limes-toolhost serve --tools-dir <DIR>
  --listen 127.0.0.1:PORT` serves the console-materialized active set under a directory,
  one tool per `/mcp/<name>` URL, hot-reloading as the directory changes; see
  [Model-proposed tools](#model-proposed-tools-adr-0033-phase-1). Exactly one of the
  manifest arguments or `--tools-dir` is required; giving both is a usage error.

In both modes the artifact's manifest permissions are translated to a deny-by-default
moonrun policy inside the toolhost; the gateway still owns credentials and the toolhost
holds none, no compiler and no DB.

The toolhost accepts an optional MCP extension field
`params.idempotency_key`. A key that is already `succeeded` or `failed` replays the
stored result; a key still `started` is returned as an unknown outcome and is never
auto-retried. Set `LIMES_TOOLHOST_STATE` to a persistent file when that record must
survive a toolhost restart.

The toolhost has no compiler and no provider/MCP key. It verifies `wasmSha256`, caps
output at 1 MiB, kills a runaway process group, and accepts both `Content-Length` and
chunked request bodies (the MoonBit gateway uses chunked encoding). The manifest format
itself is `schemas/tool-manifest.v1.json`: `limes-forge` applies the schema to what it
publishes, the verifier keeps its own parser, and both assert the shared corpus in
`tests/fixtures/schemas/tool-manifest/` ([schemas/README.md](../schemas/README.md)). This is the
`limes-mcp -> gateway -> toolhost` path; it needs no new WIT import and leaves
`work.execute` as the model's only entry primitive.

**The builder image is `limes:code-moonbit`** (`just image-code-moonbit`): it carries
`/usr/local/bin/limes-forge` (static), `/usr/local/bin/limes-toolhost` (static) and the MoonBit
toolchain (`moon`, `moonrun`) — the environment a shell-enabled session builds and tests a
tool in. It holds no provider/MCP key and no session data. The `forge` capability grant
(`LIMES_ALLOW_FORGE`, console `allow_forge`) is enforced best-effort: the host refuses a
command whose first token is `limes-forge` when the grant is off (`0`/`false`/`no`/`off`;
unset is allowed for bare CLI/legacy sessions and the console always sets it), with the same
refusal shape as the shell grant. That is a grant statement, not a security boundary; the
image is the real gate (`forge` defaults to off in `schemas/session-capabilities.v1.json`).

**The toolhost service image is `limes-toolhost:dev`** (`just image-toolhost`): static-musl
`limes-toolhost` + runtime-only `moonrun` on a Debian slim base, user `1000:1000`, no compiler,
no key. A host process binds `127.0.0.1:<port>`; a container on a private Compose/session
network binds `0.0.0.0:<port>` inside that network and must be reachable only from the gateway
(its `serve` executes artifacts, so never expose it publicly).

**Registering an artifact** uses the operator helper:

```sh
limes-toolhost register <manifest...> --url http://127.0.0.1:<port>/mcp \
  [--registry registry.json] [--server <name>] [--session <id>]... \
  [--visibility shared|session] [--print]
```

It validates each manifest and the entry's sha256, writes the `servers` entry (`url`,
`auth_header: ""`, `credential`, `tools[]`, `artifact` identity + `visibility`) and merges the
`sessions` allowlist; a re-run is idempotent and the write is atomic. `credential` defaults to
the server name, and `--visibility` defaults to `shared` for a new entry. `--print` prints the
resulting server entry without writing. It is a helper over the console's registry file — the
console stays the validator and catalog generator, and one artifact per server entry.

**Hot reload.** The console re-reads `LIMES_MCP_CONFIG_FILE` on the next MCP-touching request
when the file's text changed. The triggers are startup, `GET /api/tools` (and `HEAD`),
`POST /internal/mcp/lease`, `POST /internal/mcp/policy`, and `POST /api/sessions` (before the
launch, so a new session mounts the fresh catalog). A valid change replaces the operator
state, layers active DB tools and `limes_control` on top, and rewrites the global and
per-session catalogs, so a new artifact or allowlist entry appears without a restart. A
malformed or invalid edit (including a reserved `limes_control`/`limes_tool_*` server name)
keeps the last good state, leaves the catalog byte-identical and logs a warning; the broken
text is not re-parsed on every request and a later valid edit recovers. A registry that was
missing or invalid at startup leaves the operator registry empty with a warning until a valid
file is picked up the same way. The effective control is enabled when the operator registry
is enabled **or** `limes_control` exists (proposals on + self URL) **or** active DB tools exist
with `LIMES_TOOLHOST_URL`; with none of those, MCP stays disabled and no catalog is written.
The toolhost process itself is still started by the operator.

To build and register a tool manually, follow [the create-tool skill](../skills/create-tool/SKILL.md).

**Directory mode: `--tools-dir`.** The directory has the active-materialized layout
`<DIR>/<tool>/tool.manifest.json` + the entry `.wasm`. The entry resolves relative to the
manifest's directory (forge writes plain `tool.wasm`; the console Phase 1 validator restricts
`entry` to a plain `.wasm` filename). The toolhost scans the directory on **each request** so
additions, removals and replacements are hot; it verifies each manifest and Wasm digest, and
skips invalid or duplicate entries with a warning on stderr rather than crashing. It has no
DB, no compiler and no key. Routing:

- `POST /mcp/<name>` serves only the artifact named `<name>`: `tools/list` returns that one
  tool, and a `tools/call` with a different `params.name` is JSON-RPC error `-32602`.
- `POST /mcp` serves all currently valid tools (debug/compat); the per-tool URLs are what the
  catalog uses.
- An unknown `/mcp/<name>` is **HTTP 404**; existing idempotency, timeout and output-cap
  behaviour is unchanged.

The operator starts this service **once**; the console materializes/removes
`<home>/tools/active/<name>/` and rewrites the catalogs, so no per-tool toolhost restart or
registry edit is needed. The toolhost still never reads or writes `console.db`.

## The tool loop, closed

The loop the tool plane is built for: a model notices that a repeated task is expensive or
error-prone as ad-hoc shell, writes a tool artifact, builds and tests it, and later sessions
call it as a tool instead of re-deriving the shell pipeline. The loop is **closed** as of
2026-12-20 ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md),
roadmap item 1). Phase 1 model-proposed tool sedimentation (2026-12-22,
[ADR 0033](adr/0033-model-proposed-tool-sedimentation.md)) adds a second entry path: the
model explicitly proposes its artifact and the operator grants capabilities. The manual
operator publish path (`serve <manifest...>` + `register`) remains for external MCP servers
and manually served toolhost artifacts.

| step | who | how |
|---|---|---|
| author + build | model in a shell-enabled, `allow_forge` session | `limes:code-moonbit` carries `limes-forge`, `limes-toolhost`, `moon` and `moonrun`; the model writes `tool.json` + `src/` and runs `limes-forge build`. `LIMES_ALLOW_FORGE=0` refuses a direct `limes-forge` command (best-effort grant; the image is the gate) |
| test | same session | `limes-forge test` → `limes-toolhost run` |
| propose (model path) | model | `limes-mcp call limes_control tool.propose '{"manifest_path":"dist/tool.manifest.json"}'`; the console validates and copies the artifact to `<home>/tools/candidates/`. Empty-permission pure-compute tools auto-activate; anything requesting `fs`/`net`/`env`/`process` stays pending |
| grant / reject / revoke | operator | `GET /api/tool-proposals` and `POST /api/tool-proposals/{id}/grant|reject|revoke`; grant body `{scope?:"session"|"shared"}` (default `session`). This is a capability/safety decision, not a judgment on whether the abstraction is worth keeping |
| serve (one-time, model path) | operator | pre-provision `limes-toolhost serve --tools-dir <home>/tools/active --listen …`; each active tool is served at `/mcp/<name>` and hot-reloads as the console adds/removes tools |
| serve / register (manual path) | operator | `limes-toolhost serve <manifest...> --listen …` then `limes-toolhost register <manifest...> --url <url> --registry <file> [--session <id>]...`; the console hot-reloads the changed registry and rewrites the catalogs; for external MCP servers and manual artifacts |
| discover + call | model | `limes-mcp list` / `describe` / `call`; the per-session catalog is `$LIMES_MCP_CATALOG`; active DB tools appear as `limes_tool_<name>` when `LIMES_TOOLHOST_URL` is set, and `limes_control` appears when proposals are enabled and the console knows its own URL |
| containerized local console | operator | `start` on Linux (or `limes-launcher up` on Windows/Kiri) forwards the tool env (`LIMES_TOOLHOST_URL`, `LIMES_TOOL_AUTO_GLOBAL`, `LIMES_TOOL_PROPOSALS`) and keeps the registry/secrets mounts; the operator toolhost runs on `limes-console-net` and mounts `<home>/tools/active` read-only — see [local-first](local-first.md#tools-wasm-tool-artifacts) |

`tests/tool_loop_tests.sh` (wired into `just check`) walks the scenario offline: the manual
path builds/tests a tool, registers and serves it, and calls it tool-first through the
gateway; the model-proposed path covers pure-compute auto-activation → catalog → call through
the gateway and per-tool URL, pending elevated permissions → grant → call, reject/revoke,
session-scope versus shared, and the no-`LIMES_TOOLHOST_URL` "not served" fact. The suite
also pins the forge refusal and registry hot-add.

**What remains, and is deliberately not in this loop:**

- **Each call is still a shell + CLI round trip.** The typed `tools` sixth import was rejected
  as not a clean design ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md));
  the bridge is the chosen call path and the five imports stay final.
- **Publishing is no longer only an operator action; capability grants are the boundary.**
  A model can propose only through `limes_control`/`tool.propose`; it cannot self-grant, choose
  or widen scope, edit grants/rows/registry, reject/revoke, or start a toolhost. Empty-
  permission pure-compute tools auto-activate under explicit operator policy (session scope by
  default; `LIMES_TOOL_AUTO_GLOBAL=1` allows shared); anything with capabilities needs an
  operator grant. Manual `register` remains for external servers and manual artifacts;
  `limes_control` and `limes_tool_*` are reserved.
- **The builder is the `code-moonbit` image.** `limes:dev` has neither forge nor the MoonBit
  toolchain; a session builds only where the builder image is the agent environment.
- **The toolhost is operator-managed and DB-free.** The console materializes/removes the
  active directory and records/leases the base URL, but never starts or stops the toolhost;
  the operator pre-provisions it once. It reads only the active directory, never `console.db`,
  and a toolhost outage is an MCP upstream error, not a session failure; there is no health
  reconciliation. If `LIMES_TOOLHOST_URL` is unset, active tools remain registered/granted but
  are not listed or callable (`served: false`).
- **Local-first MCP needs operator configuration.** A reachable console listen address
  matching `LIMES_LAUNCHER_MCP_INTERNAL_URL`, `LIMES_MCP_INTERNAL_TOKEN`, the operator
  registry/secrets for external/manual servers, and `LIMES_TOOLHOST_URL` for DB tools; the
  toolhost must be reachable as the gateway sees it. The console UI has a **Proposals** view
  for model-proposed tools (sidebar; separate from the read-only Tools artifacts panel); there
  is no UI for the operator registry (external/manual servers stay file-based). With
  `LIMES_TOOLHOST_URL` unset, DB tools are not served; with the operator registry unset,
  external/manual servers are absent while env-governed DB tools and `limes_control` still
  follow their own settings.
- **A separated sandbox still breaks networked MCP.** The bridge needs the gateway reachable
  from where the command runs; the current local/Compose/Kiri deployments share the agent's
  network namespace, and a structurally separated sandbox still needs the broker deferred in
  [limitations](limitations.md#networked-mcp-breaks-once-the-sandbox-is-separated--deferred-until-the-broker).
- **No marketplace, OCI publication or per-session sidecar.** Distribution stays digest-through
  the operator registry or the console's DB-backed proposal store
  ([ADR 0019](adr/0019-oci-artifact-distribution.md)); per-session sidecars remain a future
  option ([ADR 0018](adr/0018-toolhost-lifecycle.md)).
- **MCP protocol limits stay as listed under [Phase 2](#phase-2-what-is-deliberately-missing):**
  OAuth refresh custody, a stateful SSE client, live `tools/list` import and gateway-side
  cancellation.

## Model-proposed tools (ADR 0033, Phase 1)

Phase 1 tool sedimentation ([ADR 0033](adr/0033-model-proposed-tool-sedimentation.md)) lets a
model explicitly propose a tool it built and tested; the environment validates it and the
operator grants or denies capabilities. It adds no typed import: `tool.propose` is an MCP
tool on the console-synthesized `limes_control` server, reached through the normal
`limes-mcp → gateway → console` path. The operator can review and act in the console's
**Proposals** view (v0.19.1) or through `/api/tool-proposals`; both call the same endpoints.

### `limes_control` and `tool.propose`

- The console synthesizes `limes_control` for every session when proposals are enabled
  (`LIMES_TOOL_PROPOSALS`; default on) and the console knows its own URL
  (`LIMES_LAUNCHER_MCP_INTERNAL_URL`, trailing `/` trimmed; empty = not offered). Its URL is
  `<self_url>/mcp`; its single tool is `tool.propose` with inputSchema
  `{"type":"object","properties":{"manifest_path":{"type":"string"}},"required":["manifest_path"]}`,
  allowed for every session.
- `POST /mcp` (exact console route, not `/api/*`; any non-POST is 405 with `Allow: POST` after
  auth) accepts JSON-RPC 2.0 from the gateway. Auth is
  `Authorization: Bearer <LIMES_MCP_INTERNAL_TOKEN>` plus `x-limes-session-id: <session>`;
  the gateway takes that header from its own session config and only sends it for the
  `limes_control` lease (`session_header: true`). Missing/wrong auth is HTTP 401 with
  `WWW-Authenticate: Bearer`; a missing/invalid session header is an HTTP 400 JSON error and
  a nonexistent session is HTTP 403 JSON (not a JSON-RPC error). The model cannot choose or
  spoof the session.
- Supported call: `method="tools/call"`, `params.name="tool.propose"`, `params.arguments`
  with string `manifest_path` relative to the session work copy
  (`<home>/ephemeral/<session>/work`). Example:
  `limes-mcp call limes_control tool.propose '{"manifest_path":"dist/tool.manifest.json"}'`.
- Success is HTTP 200 with a JSON-RPC `result.content[0].text` JSON fact:
  `{"candidate":{"id","name","version","status","scope","session_id","requested_permissions"},
  "auto_activated": <bool>, "message": "..."}`. Pending says the capabilities need an
  operator grant; active says the tool is active (session or shared). Validation, policy and
  limit failures are JSON-RPC error `-32000` with the clear reason; unknown method `-32601`;
  unknown tool/arguments `-32602`; invalid request shape (non-object body, wrong
  `jsonrpc`, missing/non-string method, bad id shape) `-32600`. Only `tools/call` is accepted:
  `initialize` and `tools/list` are unknown methods (`-32601`). Validation, policy, quota,
  path and digest failures are `-32000` and append `tool_propose_denied` with no rows written.
  With proposals disabled (`LIMES_TOOL_PROPOSALS=0`), `/mcp` still answers HTTP 200 with
  JSON-RPC error `-32000`:
  `{"jsonrpc":"2.0","id":…,"error":{"code":-32000,"message":"tool proposals are disabled on this console (LIMES_TOOL_PROPOSALS)"}}`;
  existing DB tools still serve.
- `limes-mcp` is unchanged: `limes_control` is an ordinary catalog server to it.

### Validation, limits and host-owned layout

The console reads only the session's host-owned work copy, validates, and copies the artifact
to host-owned `<home>/tools/`; nothing is read from the agent-writable session record.

```
<home>/tools/candidates/<tool_id>/tool.manifest.json + <entry>.wasm   # proposal record
<home>/tools/active/<name>/tool.manifest.json + <entry>.wasm          # materialized active set
```

`tool_id` is `tl_<24 lowercase hex>`; the active directory is named exactly the tool name
(`[a-z0-9_.-]`). Dirs are `0755`, files `0644` so the toolhost (a different uid) can read
them; the agent cannot write `<home>/tools/`. Manifests and artifacts carry no secrets.

Validation rejects with a clear fact and never truncates:

- Session and relative manifest path: no absolute path, NUL, `..` or empty segment; regular
  files only, no symlinks; the session work directory must exist.
- Manifest ≤ 262144 bytes (256 KiB); Wasm 1 byte–33554432 bytes (32 MiB).
- Manifest mirrors `schemas/tool-manifest.v1.json`: exact top-level keys only (`schemaVersion=1`,
  `name` matching `^[a-z][a-z0-9_.-]{0,63}$`, non-empty `version` ≤ 64 chars, `description`
  ≤ 4096 chars, plain `.wasm` `entry` filename with no separators (resolved relative to the
  manifest's directory; forge writes plain `tool.wasm`), `runtime: "moonrun-v1"`,
  object `inputSchema`, `permissions` object with only `fs`/`net`/`env`/`process` object
  values, `sourceSha256` and `wasmSha256` 64 lowercase hex, optional object `builder`; no
  other top-level keys). `sha256(wasm bytes)` must equal `wasmSha256`.
- `permissions_empty` is true only when the full manifest permission grammar is empty:
  `fs.read`/`fs.write`, `net.dns`/`net.connect`/`net.bind` and
  `env.from_host`/`env.required_from_host` are empty/absent arrays, `env.set` is an
  empty/absent object, `process.spawn` is absent or false, and there are no other
  keys/values. `{}` and the full forge empty object are empty; any non-empty value or unknown
  top-level/subkey (for example `env.read`, `exec` or `fs.extra`) is capability-bearing and
  needs an operator grant. Forge emits the full empty object, so a forge-built pure-compute
  tool auto-activates.
- Quotas: at most 200 live (pending+active) tools and 64 pending; one live (pending/active)
  tool per name; one row per `(name, version)`. Duplicate/live collisions and quota exhaustion
  are rejected with clear messages (`tool limit reached: at most 200 live tools (pending +
  active) are allowed`; `pending tool limit reached: at most 64 pending proposals are
  allowed`; a live name collision reports the existing status; a duplicate `(name, version)`
  reports that the version was already proposed). Invalid proposals are not stored as tools;
  they append a `tool_propose_denied` control event (no tool id, session and reason in the
  detail) and return the error to the model; no tool/build rows are written.
- Artifacts are copied to the candidate directory first. A valid proposal inserts the tool and
  build rows and appends `tool_proposed`; the auto path also materializes active, inserts the
  grant and appends `tool_activated`. A failure after the copy removes the candidate/active
  directories and reports the error (best-effort rollback; no half state). An operator grant
  materialization failure rolls the tool back to pending with no grant and no active
  directory.

### Auto-activation, pending and grants

Three facts are kept separate:

| fact | who decides | where |
|---|---|---|
| the proposal (artifact, name, version, requested permissions) | model | `tools`, `tool_builds`, candidate files |
| the capability grant (requested permissions approved, or auto for empty) | environment policy / operator | `capability_grants` |
| the execution (Wasm in the operator toolhost) | environment | toolhost, per materialized manifest |

- **Pure-compute tools** (`permissions_empty`) auto-activate: status `active`, a grant row
  with `grant_kind='auto'`, `granted_by='auto'` and `capabilities_json` = the requested
  (empty) permissions, and scope from operator policy. Default scope is **session** (only the
  proposing session sees the tool); `LIMES_TOOL_AUTO_GLOBAL=1` currently is the operator
  policy that pre-authorises empty-permission tools as **shared**. The model cannot choose or
  widen scope.
- **Tools with any requested capability** stay `pending` (scope `session`, proposing
  session, no active directory) until the operator grants them; grant body
  `{scope?: "session" | "shared"}` defaults to `session` and `shared` is allowed. Phase 1
  grants the requested set in full; partial narrowing and effective manifests are Phase 2.
  `granted_by` is the operator label; `grant_kind='operator'`.
- The operator can `reject` a pending proposal or `revoke` an active tool; revoke removes the
  active directory, revokes the grant and records the fact. Model sessions cannot list/manage
  grants, reject, revoke, edit rows or edit the operator registry; they see their catalog and
  tool results.
- **Auto-activation means "registered and granted"; callability is separate.** Active DB
  tools are listed and callable only when `LIMES_TOOLHOST_URL` is set and the operator has
  pre-provisioned the toolhost directory service once. With the URL unset they remain active
  in the DB with `served: false`, are absent from every catalog, and a gateway lease for them
  is HTTP 403; the proposal message includes "no toolhost URL is configured
  (LIMES_TOOLHOST_URL), so it is not served yet" — a "not served" fact for the operator.

### Operator API and control events

All routes require the operator bearer token and follow the existing `/api` auth, `Allow`,
405, 404, 409 and 500 conventions; responses contain no filesystem paths, manifest text or
secrets. The three operator POSTs return **200** `{"tool": view}` (no 201/204); unknown ids are
404, state conflicts 409, bad body/scope/session 400, and store/materialize failures 500.

| method(s) | path | behaviour |
|---|---|---|
| GET, HEAD | `/api/tool-proposals` | all DB tools, newest first: `{"tools":[view...]}` |
| GET, HEAD | `/api/tool-proposals/{id}` | one tool: `{"tool": view}`; unknown 404 |
| POST | `/api/tool-proposals/{id}/grant` | body `{scope?: "session"\|"shared"}`; empty/`{}` = `session`; pending only; 200 `{"tool": view}`; unknown 404, not pending 409, bad body/scope/session 400, materialize failure 500 (rolls back to pending, no active dir) |
| POST | `/api/tool-proposals/{id}/reject` | optional body `{reason?}`; pending only; 200 `{"tool": view}`; unknown 404, not pending 409 |
| POST | `/api/tool-proposals/{id}/revoke` | `{}` or empty; active only; 200 `{"tool": view}`; unknown 404, not active 409 |

`view` is `{id,name,version,description,status,scope,session_id,requested_permissions,
validation,created_at,activated_at,revoked_at,served}`; `validation` is the parsed build
validation JSON (or null), and `served` is true only for an active tool when
`LIMES_TOOLHOST_URL` is non-empty. `GET /api/tools` remains the operator-registry artifact
view; DB tools are listed and managed only through `/api/tool-proposals`.

Operator actions append `control_events` with the operator label as actor; malformed bodies
and unknown ids do not audit. `control_events` actors are `session:<sid>` for
`tool_propose_denied`/`tool_proposed`, `auto` for auto-activation/auto-rejection, and the
operator label for operator actions. A grant writes `tool_granted` then `tool_activated`;
reject puts the optional reason in `tool_rejected`'s detail; candidate artifacts are kept on
pending/reject/revoke while revoke removes the active directory. `control_events` is
append-only and **separate from the eleven `console_audit` actions** (tool actions write no
`console_audit` rows): its Phase 1 actions are `tool_propose_denied`, `tool_proposed`,
`tool_activated`, `tool_granted`, `tool_rejected` and `tool_revoked`. Per-call execution
evidence stays in the gateway ledger and the toolhost; no claim that the model "used" or
"liked" a tool is stored.

### Operator Proposals view (v0.19.1)

The console UI's **Proposals** view (`#proposals-toggle` in the sidebar, after
Tools/Projects → `#proposals-view`, "Tool proposals") is the operator's UI over the same
`/api/tool-proposals` endpoints. It is separate from the read-only **Tools artifacts** panel
(`#tools-view` / `GET /api/tools`, unchanged) and loads lazily when opened; there is no
proposals polling and no action on open.

- **Facts per card** (`#proposal-<i>`, `data-id`/`data-name`/`data-status`): name/version,
  status badge, description, proposing session (`#proposal-session-<i>`, or "no proposing
  session"), requested capabilities (`#proposal-permissions-<i>`: compact JSON, or
  `none (pure compute)` when effectively empty under the full grammar; unknown keys are shown
  as capability-bearing), validation presence (`#proposal-validation-<i>`; "validation
  recorded" / "no validation record"), and created/activated/revoked times
  (`#proposal-times-<i>`, only what the API sent; no invented rejection time).
- **Pending:** grant-scope select (`#proposal-scope-<i>`: `session (this session)` by default
  when `session_id` is non-null, plus `shared (all sessions)`; forced shared when there is no
  session), optional reject reason (`#proposal-reason-<i>`), **Grant capabilities**
  (`#proposal-grant-<i>`, `POST .../grant` with `{"scope":...}`) and **Reject**
  (`#proposal-reject-<i>`, `{"reason": <trimmed>}` if non-blank, else `{}`).
- **Active:** **Revoke** (`#proposal-revoke-<i>`, `POST .../revoke` `{}`) and the served fact
  (`#proposal-served-<i>`: "Served" or "Not served: set LIMES_TOOLHOST_URL and run the
  toolhost's --tools-dir (see docs)"). Active-but-unserved is a fact, not an error.
- **Rejected/revoked** cards are read-only. There is no edit form, no quality/ranking control,
  no auto-grant and no bulk approval.
- Success reloads the list and shows an ok notice; errors keep the card, chosen scope and
  reason, do not reload, and show the API/network error; a 401 returns to the token form.
  In-flight actions disable every card control and **Refresh**, and the button reads
  **Granting…** / **Rejecting…** / **Revoking…**. Drafts are keyed by proposal id and survive
  refresh/reloads and background polling. Opening Proposals closes Tools/Files/Projects, and
  selecting a session closes it.
- **Freehand copy:** the view states that model-proposed tools come from a builder session via
  `limes_control`/`tool.propose`, pure-compute tools auto-activate, capability requests wait
  for the operator's capability grant, and "You grant capabilities and safety, not whether
  the abstraction is worth keeping. No tool is selected or injected automatically." It does
  not rank, recommend, auto-grant or judge the abstraction.

See [ui/README.md](../ui/README.md) for the view's DOM ids, test coverage and CSS
architecture (every view moved to the Luna CSS Style API in v0.19.3; Proposals was the
v0.19.2 pilot; see the [v0.19.3 release notes](releases/v0.19.3.md) and
[v0.19.2 release notes](releases/v0.19.2.md)), and the
[v0.19.1 release notes](releases/v0.19.1.md). The API remains available for
automation; the view and the API share the exact status/error rules above.

### Serving, catalogs, environment and gateway

- **Per-tool URLs.** With `LIMES_TOOLHOST_URL=http://limes-toolhost:19876`, active DB tool
  `word_count` is catalog server `limes_tool_word_count`, URL
  `http://limes-toolhost:19876/mcp/word_count`, with one tool and its artifact metadata.
  `allowed_sessions` is `[session_id]` for session scope and unrestricted for shared scope;
  DB tools are independent of the operator registry's `sessions` map.
- **Per-session catalogs.** The console writes `<home>/mcp/catalogs/<session>.json` at
  startup, before a session launches, on every effective-control change (registry reload; DB
  tool activate/grant/reject/revoke), and on demand when `/internal/mcp/lease` or
  `/internal/mcp/policy` is called; it rewrites existing sessions' catalogs from the merged
  control. The agent's `LIMES_MCP_CATALOG` points at its own file. `<home>/mcp/catalog.json`
  stays the global default. The gateway's per-session lease/policy remains authoritative.
- **Reserved names.** Operator registry entries may not be named `limes_control` or start
  with `limes_tool_` (a registry-load error); DB tools use `limes_tool_<name>`. Proposal names
  are not reserved-checked: a model-proposed tool named `limes_control` simply becomes
  `limes_tool_limes_control`; only the operator registry enforces the reserved names.
- **Gateway lease.** `POST /internal/mcp/lease` special-cases `limes_control`: with proposals
  enabled, the self URL set and the session allowed, it returns the console's `limes_control`
  URL, the internal bearer token, `auth_header: "authorization"` and `"session_header": true`.
  The gateway sends `x-limes-session-id` from its own session configuration only when that
  flag is true; external/operator/DB tool-host leases do not carry it, and a caller-supplied
  session header is never forwarded. When proposals are off or the self URL is unset, the
  lease is HTTP 403 with `tool proposals are disabled on this console
  (LIMES_TOOL_PROPOSALS)` or `the console control server is not configured
  (LIMES_LAUNCHER_MCP_INTERNAL_URL is unset)`.
- **Once per deployment, not per tool.** The operator pre-provisions the toolhost with
  `serve --tools-dir <active dir>`; the console materializes/removes active directories and
  rewrites catalogs. The operator does not restart the toolhost or edit the registry per
  proposed tool.

Environment and config:

| variable | default | meaning |
|---|---|---|
| `LIMES_TOOLHOST_URL` | empty | base URL of the pre-provisioned toolhost, e.g. `http://limes-toolhost:19876` (trailing `/` trimmed); empty = active DB tools are not listed/callable (`served: false`) |
| `LIMES_TOOL_AUTO_GLOBAL` | off | `1`/`true`/`yes`/`on` lets empty-permission tools auto-activate as `shared`; otherwise auto-activation is `session` scope |
| `LIMES_TOOL_PROPOSALS` | on | `0`/`false`/`no`/`off` disables the `limes_control` server and `/mcp` proposals; existing DB tools still serve |
| `LIMES_LAUNCHER_MCP_INTERNAL_URL` | empty | console self URL used for `limes_control` (e.g. `http://limes-console:18991`); empty = control server not offered |
| `LIMES_MCP_CONFIG_FILE`, `LIMES_MCP_SECRETS_DIR`, `LIMES_MCP_INTERNAL_TOKEN` | — | operator registry/secrets and internal bearer token as before; `limes_control` and `limes_tool_*` are reserved |

`limes-console start` forwards `LIMES_TOOLHOST_URL`, `LIMES_TOOL_AUTO_GLOBAL` and
`LIMES_TOOL_PROPOSALS` into the console container when set (alongside the existing
registry/secrets/internal-URL wiring); it does not forward unrelated variables.

### Operator workflow

1. **Build and test** the tool in a `limes:code-moonbit` session with `shell` and `forge`.
2. **Let the model propose** it (`tool.propose`): pure-compute tools auto-activate; anything
   requesting capabilities stays pending.
3. **Grant, reject or revoke** in the console's **Proposals** view or through
   `/api/tool-proposals` (capability authority, not an abstraction judgment). Rejected/revoked
   tools stay as facts; active tools show **Served** or **Not served**.
4. **Serve once**: run `limes-toolhost serve --tools-dir <home>/tools/active --listen
   0.0.0.0:19876` on the private network (local) or as the toolhost Deployment/Service
   (K8s), mounting the active directory read-only, and set `LIMES_TOOLHOST_URL` for the
   console/`start`; set `LIMES_TOOL_AUTO_GLOBAL=1` only if pure-compute tools should be shared.
5. **Call** through the normal bridge (`limes-mcp list` / `call`), or keep using manual
   `register` + registry for external MCP servers and manually served artifacts.

### Security, Freehand and Phase 1 non-goals

The credential boundary is unchanged: the provider/MCP key stays in the gateway; the console
holds the internal MCP token; the toolhost has no DB, compiler or key; manifests/artifacts/DB
carry no secrets; `x-limes-session-id` only reaches the console's control server; the toolhost
must stay on the private network because it executes artifacts. The console remains the only
writer of `console.db`; the toolhost reads only the materialized active directory.

**Freehand check** ([ADR 0033 §Freehand check](adr/0033-model-proposed-tool-sedimentation.md#freehand-check)):

- **Model decides strategy:** whether an implementation is worth keeping, what to propose,
  which tools to call and whether to retry after a rejection; no capability-gap counter, no
  automatic capture of successful shell commands, no `reusable` flag on ordinary calls, no
  planner/compactor/scheduler and no host-side auto-proposal.
- **Environment supplies facts and bounds:** validation results, capability denials, quotas,
  pending/granted states and "not served" are facts, not hidden prompt policy; no per-command
  or per-file approval; the host never rewrites the model's source or artifact.
- **Capability authority stays with the operator/environment:** the operator grants/denies
  capabilities and may revoke; the model cannot self-grant, widen scope or edit grants; pure
  compute is pre-authorised by explicit operator policy (`LIMES_TOOL_AUTO_GLOBAL`, default
  off); the operator's action is never a judgment that the abstraction is worth keeping.
- **Host records are host-owned facts:** tools/builds/grants/control events and artifacts are
  under the console's DB/state root, outside agent-writable paths; no secrets; no sixth import.
- **Model-facing visibility:** the catalog is read-only discovery, per-session catalogs show
  only allowed tools, and there is no hidden executor substitution or automatic escalation.
- **Evidence and limits:** all control transitions are audited; limits reject clearly and
  never truncate; artifacts stay digest-bound; rejected/revoked tools remain facts.

**Phase 1 explicitly does not do:** auto-deopt, shell fallback, executor routing; session-
workspace/filesystem tools; capability-grammar v2, partial narrowing or effective manifests;
`value_ref`/secret broker; multi-node; OCI signing/marketplace; tool
version upgrade/rollback beyond one row per `(name, version)` and one live name; automatic
tool use, recommendation, prompt injection or usage claims.

## Artifact metadata and `GET /api/tools`

`GET /api/tools` remains the operator-registry artifact view; model-proposed DB tools are
listed and managed through `/api/tool-proposals` (see
[Model-proposed tools](#model-proposed-tools-adr-0033-phase-1)), not here. The registry entry
for a local Wasm tool may carry an optional `artifact` object, so the console records the
metadata ADR 0017 §4 asks for in the same registry as the MCP server (no second registry). `limes-toolhost register` writes this shape from the artifact's
`dist/tool.manifest.json` (digest-checked); the operator can also supply it by hand:

```json
{
  "name": "limes_tools",
  "url": "http://127.0.0.1:PORT/mcp",
  "auth_header": "",
  "tools": [{"name": "hello_tool", "description": "hello", "inputSchema": {"type": "object"}}],
  "artifact": {
    "name": "hello_tool",
    "version": "0.1.0",
    "description": "A tiny tool artifact used by the offline tests",
    "runtime": "moonrun-v1",
    "inputSchema": {"type": "object", "properties": {}},
    "permissions": {"fs": {"read": [], "write": []}},
    "sourceSha256": "<64 lowercase hex>",
    "wasmSha256": "<64 lowercase hex>",
    "visibility": "shared"
  }
}
```

Required fields are `name`, `version`, `description`, `runtime`, `sourceSha256` and
`wasmSha256`; `inputSchema` defaults to `{}`, `permissions` to `{}` and `visibility` to
`"shared"`. When present, `artifact` must be a JSON object with the manifest's identity:
`runtime` is exactly `moonrun-v1`, both digests are exactly 64 lowercase hex characters,
`name` starts with a lowercase ASCII letter and continues with lowercase ASCII letters,
digits, `_`, `-` or `.` (at most 64 characters), `version` is non-empty, `description` is
a string (it may be empty), `visibility` is exactly `shared` or `session`, and the
artifact `name` is unique across the registry. Any violation fails the whole registry
load — the console logs a warning and disables MCP control, as for any malformed entry —
and unknown extra fields are ignored. A server without `artifact` is a legacy MCP server:
unchanged behaviour, not listed by `GET /api/tools`, still governed by `sessions`.

Visibility is enforced by the same allowlist check that feeds `lease`, the policy/catalog
JSON and `/internal/mcp/policy`:

- `shared` (or no `artifact`): no `sessions` entry means every session may use the
  server; an explicit entry limits it to the listed sessions.
- `session`: an entry is required; no entry means no session may use it, and an explicit
  entry lists the allowed sessions.

`GET /api/tools` (and `HEAD`; `POST`/`DELETE` are 405 with `Allow: GET,HEAD`) requires the
operator bearer token and is read-only. It lists servers with an `artifact` in registry
order; a disabled control or no artifacts returns `{"tools":[]}`.

```json
{"tools": [
  {"name": "hello_tool", "version": "0.1.0",
   "description": "A tiny tool artifact used by the offline tests",
   "runtime": "moonrun-v1", "inputSchema": {"type": "object", "properties": {}},
   "permissions": {"fs": {"read": [], "write": []}},
   "sourceSha256": "…", "wasmSha256": "…", "visibility": "shared",
   "server": "limes_tools", "allowedSessions": null}
]}
```

`server` is the registry entry's name. `allowedSessions` is the explicit `sessions` array
when the server has one, `null` when visibility is `shared` and there is no entry, and
`[]` when visibility is `session` and there is no entry. The response never includes the
server `url`, `auth_header`, `credential`, the secrets directory, file paths or the
console token.

## The gateway route

`POST /mcp/<server>/<tool>`, added to `gateway/src/main.mbt`:

- A server is configured when `LIMES_MCP_<SERVER>_URL` is set. With no key variable it is
  called unauthenticated (a public MCP endpoint). Unset URL → **404**
  `{"error":{"message":"gateway: MCP server '<name>' is not configured"}}`; the message never
  mentions another server's configuration or key.
- `LIMES_MCP_<SERVER>_KEY` or `LIMES_MCP_<SERVER>_KEY_FILE` (file contents, trailing newline
  trimmed) is the credential. It is added as `Authorization: Bearer <key>` by default;
  `LIMES_MCP_<SERVER>_AUTH_HEADER=x-api-key` sends the key verbatim under that header instead.
- The body is accepted in two shapes, and the JSON-RPC envelope is always rebuilt here so the
  gateway is the single place that speaks the protocol:
  - `{"jsonrpc":"2.0","id":...,"method":"tools/call","params":{"name":"<tool>","arguments":{...}}}`
    (what `limes-mcp` sends; `params.name` must match the path),
  - `{"arguments": {...}}` — a shorthand for `curl` and other hand-written callers.
- Headers to the upstream: `Content-Type: application/json`,
  `Accept: application/json, text/event-stream`, plus the credential. For the console's
  `limes_control` lease (`session_header: true`) only, the gateway also adds
  `x-limes-session-id: <LIMES_SESSION_ID>` from its own session config; external, operator and
  DB-tool-host leases never get a session header, and a caller-supplied header is not
  forwarded. All other lease JSON is unchanged.
- **2xx is passed through unchanged** (status, content-type, body). **Non-2xx becomes this
  gateway's error JSON** with the upstream's own message when it sent one; 502 when the
  upstream is unreachable.
- No timeout is imposed on the upstream call in Phase 1; the client's timeout bounds how long
  the model waits, and the ledger line is written when the upstream finishes (see Phase 2).

What the gateway actually forwards, captured from `tests/mock_mcp.py`:

```
POST /mcp/github/search_code        (gateway receives)
{"jsonrpc":"2.0","id":1796971937124,"method":"tools/call","params":{"name":"search_code","arguments":{"q":"needle"}}}

POST http://127.0.0.1:<mock>/ok    (gateway sends upstream)
authorization: Bearer sk-mcp-secret-demo
accept: application/json, text/event-stream
content-type: application/json
{"jsonrpc":"2.0","id":1796971937124,"method":"tools/call","params":{"name":"search_code","arguments":{"q":"needle"}}}
```

## The ledger

MCP calls append to the same `$LIMES_AUDIT_FILE` as model calls, because the ledger's job is to
show everything the model caused. Tokens are 0 and cost is null: the spend happened at a
provider this gateway is not billing. A real line (with the audit chain's `prev`/`hash`):

```json
{"ts":1796971937,"model":"mcp:github/search_code","input_tokens":0,"output_tokens":0,"cached_tokens":0,"cost_usd":null,"status":200,"duration_ms":2,"prev":"0000…0000","hash":"a435e144…377b"}
```

A failed call records the upstream status and its message in `error`; a call to an
unconfigured server is refused before any upstream request and is not ledgered (there was no
tool call to record). `jq -c 'select(.model|startswith("mcp:"))' usage.jsonl` is the audit
query for "the model also called external tools".

## Deployment

The catalog is read-only in the agent; the credentials are in the gateway.

- `deploy/compose.yaml`: agent gets `LIMES_MCP_CATALOG=/mcp/catalog.json` and mounts
  `${MCP_CATALOG_DIR:-./deploy/mcp}:/mcp:ro`. The gateway has commented examples
  (`LIMES_MCP_GITHUB_URL`, `LIMES_MCP_GITHUB_KEY_FILE`) and mounts
  `${MCP_SECRETS_DIR:-./deploy/mcp-secrets}:/mcp-secrets:ro` for file-form secrets.
  `deploy/mcp/README.md` has the details.
- `deploy/kubernetes.yaml`: agent mounts an `emptyDir` named `mcp` at `/mcp:ro` (replace with
  a ConfigMap/PVC for a real catalog); the gateway's MCP variables are commented examples,
  including a `secretKeyRef` for the key.
- **Model-proposed toolhost (Phase 1):** on the containerized local stack, run the
  operator-managed toolhost once on `limes-console-net` with
  `serve --tools-dir <home>/tools/active --listen 0.0.0.0:19876`, mounting the console's
  `<home>/tools/active` read-only at the same path; set `LIMES_TOOLHOST_URL=http://limes-toolhost:19876`
  (and optionally `LIMES_TOOL_AUTO_GLOBAL=1`) for the console (`start` forwards these env
  names). On Kubernetes, the toolhost Deployment mounts the console's `limes-console-state`
  claim read-only for `--tools-dir`, and the console env sets `LIMES_TOOLHOST_URL` to the
  toolhost Service base URL; this is single-node Phase 1 like the console DB. The
  [local-first](local-first.md#tools-wasm-tool-artifacts) and [Kubernetes
  README](../k8s/README.md#tool-sedimentation-phase-1-adr-0033) sections have the full recipe; the manual
  `register`/registry path remains for external MCP servers and manual artifacts.
- The `limes-mcp` binary is in the **agent** image on `PATH`: `just mcp-musl`, then
  `COPY target/x86_64-unknown-linux-musl/release/limes-mcp /usr/local/bin/limes-mcp` in
  `deploy/container/Containerfile`. The gateway image does not need it; where the binary is
  missing from a deployment, mount it into the agent with a read-only volume.

Static-build check:

```sh
$ just mcp-musl
built target/x86_64-unknown-linux-musl/release/limes-mcp (844496 bytes, static)
```

## Tests

Model-proposed tools (ADR 0033 Phase 1) are covered at each boundary: `console/db` schema
v4/migration/constraints/append-only triggers/status transitions/grants/counts/atomicity;
`console/launcher/tools` validation and candidate/active materialization (paths, manifest/sha,
permissions-empty, quotas, rollback, modes); `console/core`/`console/server` `/mcp` control
path, operator API statuses and control events, catalog merge, per-session catalogs, reserved
names and `served`; gateway `session_header` (only the control lease); and `limes-toolhost`
directory mode (per-tool routing, hot add/remove/replace, invalid/duplicate skip, wrong-name
rejection, usage errors). `tests/tool_loop_tests.sh` adds the end-to-end model-proposed flow
(pure-compute auto → catalog → call; pending elevated → grant → call; reject/revoke;
session/shared; no-URL fact) alongside the manual build/register/call loop. Existing golden,
smoke, UI, deploy and security gates are unchanged; totals are published in
[README](../README.md) and [verification](verification.md).

`tests/mcp_tests.sh` (run by `just mcp-test`) starts a real gateway and a mock MCP server on
loopback, and checks: catalog discovery and a missing catalog; the upstream body is correct
JSON-RPC with the caller's arguments; the gateway adds the credential (inline key, key file
with trailing newline trimmed, custom header, no key for a public server); the credential
appears in neither `limes-mcp` output nor the gateway log; the ledger line is
`mcp:<server>/<tool>` with zero tokens and null cost; an unconfigured server is 404 and not
ledgered; an upstream failure maps to a clear error and a ledger line; unknown server/tool,
bad arguments, a dead gateway and a timeout all fail clearly. `crates/mcp/` also carries unit tests
for catalog parsing, server-name normalization, JSON-RPC construction, timeout parsing and
error mapping.

## Phase 2 (what is deliberately missing)

- **SSE / full Streamable HTTP.** The gateway forwards SSE response bytes and the standard
  endpoint; the CLI is still one request per invocation and does not parse event streams or
  maintain `Mcp-Session-Id` across calls. A stateful client is the next step.
- **Tool schemas.** The console catalog now carries `inputSchema` when the operator supplies it,
  and `limes-mcp describe` prints it. A live `tools/list` import is the remaining piece.
- **Host-native import — rejected, not pending.** Phase 1 keeps MCP at the command layer on
  purpose: no new host code, no new boundary. The typed `tools` sixth import proposed in
  [ADR 0014](adr/0014-tools-capability.md) was rejected when the tool loop closed
  ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)); the constrained
  `limes-mcp` bridge is the call path and the five imports stay final.
- **Cancellation and gateway-side timeouts.** A client that times out leaves the gateway's
  upstream request running; the ledger line arrives late. Phase 2 ties upstream cancellation
  to the client connection and adds `LIMES_MCP_UPSTREAM_TIMEOUT_MS`.
- **OAuth-capable servers.** Static key/bearer credentials are implemented through the console
  lease. OAuth refresh-token custody and automatic refresh are not implemented yet; a
  deployment can place a pre-exchanged access token in the server's secret file for now.
- **Big responses.** The whole tool result is buffered in memory and printed; there is no
  streaming to the model and no size cap beyond the transport's.
- **Directory catalogs.** One file per consumer, `$LIMES_MCP_CATALOG` (the console writes
  per-session files under `<home>/mcp/catalogs/`). An operator-managed directory of `*.json`
  catalogs is still a small Phase 2 convenience.

## Phase 2: console-owned credentials

The single-operator console can own the MCP server registry and credentials:

```text
console (operator-only /config)
  servers.json          names, URLs, auth headers, tool schemas, session allowlist
  mcp-secrets/<name>    one credential file, 0600, never mounted into an agent
        |
        | authenticated internal API
        v
per-session gateway
  verifies x-limes-session-token
  loads /mcp/<server> or /mcp/<server>/<tool>
  leases the credential from the console
  injects the auth header and forwards
```

Environment:

| variable | process | meaning |
|---|---|---|
| `LIMES_MCP_CONFIG_FILE` | console | operator MCP registry (external/manual servers); empty disables the operator registry but DB active tools and `limes_control` can still work when configured |
| `LIMES_MCP_SECRETS_DIR` | console | directory of per-server credential files |
| `LIMES_MCP_INTERNAL_TOKEN` | console + gateway | service token for the internal lease API and the console control server |
| `LIMES_LAUNCHER_MCP_INTERNAL_URL` | console launcher | URL the gateway uses for the console (the socket stack sets `http://limes-console:18991`; K8s uses the console Service); also the console self URL for `limes_control` |
| `LIMES_TOOLHOST_URL` | console | base URL of the operator-preprovisioned toolhost for active DB tools (`http://limes-toolhost:19876`); empty = `served:false`, not listed/callable |
| `LIMES_TOOL_AUTO_GLOBAL` | console | `1`/`true`/`yes`/`on` lets empty-permission tools auto-activate `shared` (default `session`) |
| `LIMES_TOOL_PROPOSALS` | console | default on; `0`/`false`/`no`/`off` disables `/mcp` proposals and `limes_control` |
| `LIMES_MCP_SESSION_TOKEN` | agent + gateway | opaque per-session capability token |
| `LIMES_SESSION_ID` | gateway | session id sent with a lease request; forwarded as `x-limes-session-id` only for the `limes_control` lease |

The gateway no longer treats `LIMES_MCP_<SERVER>_*` as the primary path. It uses the console
lease when `LIMES_CONSOLE_INTERNAL_URL` is set, and keeps the environment form only for older
deployments. A call without the session token is refused; an unknown session/server/tool is
refused before any upstream request.

The console writes the effective catalogs (operator registry + active DB tools +
`limes_control`) to `<home>/mcp/catalog.json` and per-session
`<home>/mcp/catalogs/<session>.json`; a launcher points each agent at its own file as
`/state/mcp/catalogs/<session>.json`. On the containerized local stack, export the registry path
and secrets directory (`LIMES_MCP_CONFIG_FILE`, `LIMES_MCP_SECRETS_DIR`, both outside
`LIMES_HOME`) and optionally `LIMES_TOOLHOST_URL` / `LIMES_TOOL_AUTO_GLOBAL` /
`LIMES_TOOL_PROPOSALS`, then run `limes-console setup`/`start`; the bootstrap mounts the
registry/secrets read-only at `/mcp/registry.json` and `/mcp/secrets`, forwards the tool env,
sets `LIMES_LAUNCHER_MCP_INTERNAL_URL=http://limes-console:18991` and a fresh
`LIMES_MCP_INTERNAL_TOKEN`, and reuses `limes-console-net` for the console and every session
pair. The operator runs `limes-toolhost:dev` on that same network: `--tools-dir` for active DB
tools at `http://limes-toolhost:19876/mcp/<name>`, or explicit manifests at
`http://limes-toolhost:19876/mcp` for manual artifacts. Under `serve` (a hand-run container or
Kubernetes) the same `LIMES_MCP_*`/`LIMES_LAUNCHER_MCP_INTERNAL_URL` plus tool variables
configure the state. Setting both the launcher URL and the internal token also enables provider
leasing (the URL alone does not; `LIMES_LAUNCHER_PROVIDER_LEASE=1` can be explicit), so the
gateway receives a lease instead of a provider key — `start` still requires its own
`provider.key` for preflight and as the console's fallback lease source. The operator recipe is
in [local-first](local-first.md#tools-wasm-tool-artifacts).

`tests/mcp_console_tests.sh` starts a real console, a mock MCP server, a keyless gateway and
`limes-mcp`, and checks the lease, standard `/mcp/{server}` route, wrong-token refusal and
fail-closed behaviour after the console is killed.

## Phase 2 design

The Phase 1 relay is superseded by [ADR 0013](adr/0013-mcp-gateway.md). The durable shape is:

- the console owns the MCP server registry, tool catalog, encrypted credentials and per-session
  allowlist;
- the per-session gateway verifies an opaque session capability token and leases credentials
  from the console's internal read-only API;
- `POST /mcp/{server}` carries standard MCP JSON-RPC and the legacy
  `POST /mcp/{server}/{tool}` remains as a compatibility shorthand;
- the `limes-mcp` crate becomes a reusable MCP client library plus the CLI;
- stdio MCP servers, multiuser/RBAC, resources/prompts/sampling and automatic tool selection are
  explicitly out of scope for v1.

Phase 1's environment-key path is a migration aid, not the target deployment. The console
lease path is now implemented for static bearer/API-key servers; OAuth refresh-token custody
and a stateful SSE client remain the next MCP increments. A typed host tool import is not one
of them: it was rejected ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)).
New deployments should use the console lease path.
