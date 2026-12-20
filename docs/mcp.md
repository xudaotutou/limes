# MCP — external tools through the credential gateway

Status: Phase 2 partial. The console owns the MCP registry and per-server secret files; a
per-session gateway verifies a session capability token, leases a credential from the console,
and proxies standard MCP JSON-RPC. The legacy Phase 1 environment-key relay remains as a
compatibility path. OAuth refresh-token custody and true streaming are still pending.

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
| the catalog | the model (`cat`/`limes-mcp list`) | `/mcp/catalog.json`, read-only, `$LIMES_MCP_CATALOG` |
| the credentials | the gateway only | gateway environment, `LIMES_MCP_<SERVER>_*` |

## The catalog

One JSON file, mounted read-only, named by `$LIMES_MCP_CATALOG` (default `/mcp/catalog.json`):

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

## `limes-mcp`

A small static Rust binary (`crates/mcp/`, `just mcp-musl`) that runs **inside the sandbox**. It
holds no credential and has no network route except loopback.

```sh
limes-mcp list              # servers and tools, human readable
limes-mcp list --json       # the catalog document, machine readable
limes-mcp call github search_code '{"query": "fn main"}'
limes-mcp call public ping  # arguments default to {}
limes-mcp call limes_tools hello_tool '{}' --idempotency-key call-1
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

A local artifact server is optional and sits behind the same gateway. One
`limes-toolhost serve <manifest...> --listen 127.0.0.1:PORT` process serves one or
more artifacts at `/mcp`; register that URL as one MCP server in the operator
registry. The simple deployment starts with one artifact per process. The existing `sessions` map is then the per-session tool allowlist; the
entry may also carry the optional `artifact` metadata described below. The
artifact's manifest permissions are translated to a deny-by-default moonrun policy
inside the toolhost; the gateway still owns credentials and the toolhost holds none.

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
launch, so a new session mounts the fresh catalog). A valid change replaces the in-memory
state and rewrites `<home>/mcp/catalog.json`, so a new artifact or allowlist entry appears
without a restart. A malformed or invalid edit keeps the last good state, leaves the catalog
byte-identical and logs a warning; the broken text is not re-parsed on every request and a
later valid edit recovers. A registry that was missing or invalid at startup leaves MCP
disabled with a warning until a valid file is picked up the same way. With no registry
configured (`LIMES_MCP_CONFIG_FILE` unset/empty) the state stays disabled and no catalog is
written. The toolhost process itself is still started by the operator.

To build and register a tool, follow [the create-tool skill](../skills/create-tool/SKILL.md).

## The tool loop, closed

The loop the tool plane is built for: a model notices that a repeated task is expensive or
error-prone as ad-hoc shell, writes a tool artifact, builds and tests it, an operator publishes
it, and later sessions call it as a tool instead of re-deriving the shell pipeline. The loop
is **closed** as of 2026-12-20 ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md),
roadmap item 1); operator publish remains the one human step by design.

| step | who | how |
|---|---|---|
| author + build | model in a shell-enabled, `allow_forge` session | `limes:code-moonbit` carries `limes-forge`, `limes-toolhost`, `moon` and `moonrun`; the model writes `tool.json` + `src/` and runs `limes-forge build`. `LIMES_ALLOW_FORGE=0` refuses a direct `limes-forge` command (best-effort grant; the image is the gate) |
| test | same session | `limes-forge test` → `limes-toolhost run` |
| serve | operator | `limes-toolhost serve <manifest...> --listen 127.0.0.1:<port>` (host) or the `limes-toolhost:dev` image on a private network; loopback for a host process, `0.0.0.0` inside a private Compose/session network, gateway-only |
| register | operator | `limes-toolhost register <manifest...> --url <url> --registry <file> [--session <id>]...`; the console hot-reloads the changed registry on the next MCP-touching request and rewrites `<home>/mcp/catalog.json` — no restart |
| discover + call | model | `limes-mcp list` / `describe` / `call`; tool-first (`shell: false`) permits only the constrained `limes-mcp` bridge, and the call is one shell + CLI round trip |
| containerized local console | operator | `start` on Linux (or `limes-launcher up` on Windows/Kiri) with the registry file and secrets dir mounted into the console container; the console runs on `limes-console-net` as `limes-console`, the operator toolhost is `http://limes-toolhost:19876/mcp`; catalog auto-generated and the gateway leases the URL — see [local-first](local-first.md#tools-wasm-tool-artifacts) |

`tests/tool_loop_tests.sh` (wired into `just check`) walks the scenario offline: session A
builds and tests a tool, the operator registers and serves it, session B discovers and calls it
tool-first, the result reaches the transcript and the gateway ledger carries the
`mcp:<server>/<tool>` line. The same suite pins the forge refusal and the registry hot-add.

**What remains, and is deliberately not in this loop:**

- **Each call is still a shell + CLI round trip.** The typed `tools` sixth import was rejected
  as not a clean design ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md));
  the bridge is the chosen call path and the five imports stay final.
- **Publishing is still an operator action.** The model builds a session-local artifact and
  asks for it to be registered; it cannot edit the operator registry, start a toolhost, or
  widen another session's allowlist.
- **The builder is the `code-moonbit` image.** `limes:dev` has neither forge nor the MoonBit
  toolchain; a session builds only where the builder image is the agent environment.
- **The toolhost is operator-managed.** The console records/leases its URL but never starts or
  stops it; the operator chooses the artifact list, address and lifetime ([ADR 0018](adr/0018-toolhost-lifecycle.md)).
- **Local-first MCP needs operator configuration.** A container-reachable console listen
  address matching `LIMES_LAUNCHER_MCP_INTERNAL_URL`, plus `LIMES_MCP_CONFIG_FILE`,
  `LIMES_MCP_SECRETS_DIR` and `LIMES_MCP_INTERNAL_TOKEN`; there is no console UI/API for the
  registry, and an unset registry leaves MCP disabled.
- **A separated sandbox still breaks networked MCP.** The bridge needs the gateway reachable
  from where the command runs; the current local/Compose/Kiri deployments share the agent's
  network namespace, and a structurally separated sandbox still needs the broker deferred in
  [limitations](limitations.md#networked-mcp-breaks-once-the-sandbox-is-separated--deferred-until-the-broker).
- **No marketplace, OCI publication or per-session sidecar.** Distribution stays
  digest-through-the-operator-registry ([ADR 0019](adr/0019-oci-artifact-distribution.md));
  per-session sidecars remain a future option ([ADR 0018](adr/0018-toolhost-lifecycle.md)).
- **MCP protocol limits stay as listed under [Phase 2](#phase-2-what-is-deliberately-missing):**
  OAuth refresh custody, a stateful SSE client, live `tools/list` import and gateway-side
  cancellation.

## Artifact metadata and `GET /api/tools`

The registry entry for a local Wasm tool may carry an optional `artifact` object, so the
console records the metadata ADR 0017 §4 asks for in the same registry as the MCP server
(no second registry). `limes-toolhost register` writes this shape from the artifact's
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
  `Accept: application/json, text/event-stream`, plus the credential.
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
- **Directory catalogs.** One file, `$LIMES_MCP_CATALOG`. A directory of `*.json` files is a
  small Phase 2 convenience.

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
| `LIMES_MCP_CONFIG_FILE` | console | operator MCP registry; empty disables MCP |
| `LIMES_MCP_SECRETS_DIR` | console | directory of per-server credential files |
| `LIMES_MCP_INTERNAL_TOKEN` | console + gateway | service token for the internal lease API |
| `LIMES_LAUNCHER_MCP_INTERNAL_URL` | console launcher | URL the gateway uses for the console (the socket stack sets `http://limes-console:18991`; K8s uses the console Service) |
| `LIMES_MCP_SESSION_TOKEN` | agent + gateway | opaque per-session capability token |
| `LIMES_SESSION_ID` | gateway | session id sent with a lease request |

The gateway no longer treats `LIMES_MCP_<SERVER>_*` as the primary path. It uses the console
lease when `LIMES_CONSOLE_INTERNAL_URL` is set, and keeps the environment form only for older
deployments. A call without the session token is refused; an unknown session/server/tool is
refused before any upstream request.

The console writes the agent's catalog to `<home>/mcp/catalog.json` from the validated registry
(and rewrites it on hot reload); a launcher points the agent at it as
`/state/mcp/catalog.json`. On the containerized local stack, export the registry path and
secrets directory (`LIMES_MCP_CONFIG_FILE`, `LIMES_MCP_SECRETS_DIR`, both outside
`LIMES_HOME`) and run `limes-console setup`/`start`; the bootstrap mounts them read-only at
`/config/mcp-registry.json` and `/config/mcp-secrets`, sets
`LIMES_LAUNCHER_MCP_INTERNAL_URL=http://limes-console:18991` and a fresh
`LIMES_MCP_INTERNAL_TOKEN`, and reuses `limes-console-net` for the console and every session
pair. The operator runs `limes-toolhost:dev` on that same network and registers
`http://limes-toolhost:19876/mcp`. Under `serve` (a hand-run container or Kubernetes) the four
`LIMES_MCP_*`/`LIMES_LAUNCHER_MCP_INTERNAL_URL` variables configure the same state. Setting
both the launcher URL and the internal token also enables provider leasing (the URL alone does
not; `LIMES_LAUNCHER_PROVIDER_LEASE=1` can be explicit), so the gateway receives a lease
instead of a provider key — `start` still requires its own `provider.key` for preflight and as
the console's fallback lease source. The operator recipe is in
[local-first](local-first.md#tools-wasm-tool-artifacts).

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
