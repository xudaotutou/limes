# ADR 0013 — MCP gateway: console control plane and per-session credential proxy

Status: accepted
Date: 2026-12-18

## Context

MCP is the standard way a limes run reaches external tools, but the Phase 1 relay in
`gateway/src/main.mbt` has three limits that now matter:

- credentials are read from the gateway's own environment, so a central console cannot own
  them or rotate them;
- one call is a hand-written `tools/call` envelope, not an MCP session: no
  `initialize`, `tools/list`, SSE, `Mcp-Session-Id` or protocol-version negotiation;
- the gateway is an unauthenticated loopback server, so any command in the sandbox can call
  every configured MCP server.

The Kiri socket path adds a second constraint: the console now creates sibling agent and
gateway containers, and a finished session can be continued by replacing those containers.
Any credential or session capability must survive that replacement without putting a
long-lived key in the agent container.

## Decision

MCP is split into four components.

### 1. Console: MCP control plane

The console stores the operator's MCP server registry and credentials:

- server name, URL, transport, auth type, scopes and tool allowlist;
- a read-only tool catalog with `name`, `description` and `inputSchema`;
- encrypted credentials: static API key, bearer token or OAuth2 refresh token;
- one policy per session (or one default policy under the single-operator model).

It exposes a separate internal HTTP surface for the gateway:

```
GET  /internal/mcp/policy?session_id=...
POST /internal/mcp/lease
POST /internal/mcp/oauth-token
```

Requests are authenticated by a dedicated service token or mTLS. These endpoints are
read-only from the gateway's point of view: the gateway can ask for a policy and a
short-lived credential lease; it cannot create, update, delete or list every secret.
Refresh tokens never leave the console.

The public console UI and API stay on the existing bearer-token surface. The internal
surface is not published to the host on the Kiri path.

### 2. Gateway: per-session credential proxy

There is still one gateway sidecar per session. It:

- verifies a per-session capability token before serving an MCP request;
- loads the session policy from the console once and caches it;
- leases a credential by server name, caches it until expiry, and injects the header;
- forwards MCP JSON-RPC to the configured server;
- writes one ledger line per call;
- enforces timeout, response-size and cancellation bounds;
- redacts errors and logs;
- never runs a command and never stores a refresh token.

The protocol surface is:

```
POST /mcp/{server}          standard MCP JSON-RPC (initialize/tools/list/tools/call)
POST /mcp/{server}/{tool}   compatibility shorthand for tools/call
```

The first form is the durable one. The second remains for `limes-mcp` and existing scripts.

The gateway does not speak a second tool system. It is an authenticated, credential-injecting
reverse proxy; Streamable HTTP and SSE parsing belong to the MCP client library so the same
implementation can later serve a host-side tool capability.

### 3. MCP client library

`crates/mcp` becomes a library plus the `limes-mcp` binary. It owns:

- `initialize` and `notifications/initialized`;
- `tools/list` and `tools/call`;
- Streamable HTTP, SSE, `Mcp-Session-Id` and `MCP-Protocol-Version`;
- timeouts, cancellation, JSON-RPC errors and response-size caps.

It never reads a credential. It sends only the session capability token to the gateway.

### 4. Agent integration: CLI first, native capability later

The first shipped integration keeps Freehand's shell primitive: the model reads a read-only
catalog and invokes `limes-mcp list|describe|call`. This requires no WIT change and keeps the
host out of tool selection.

A typed `tools` import (or a host-mediated action) is deliberately deferred to a separate ADR.
If added, it must preserve the rule that the model chooses tools; the host only lists,
describes and executes an allowed capability. **Update (2026-12-20):** that separate ADR was
[ADR 0014](0014-tools-capability.md), and its typed `tools` option was **rejected** when the
tool loop closed ([ADR 0029](0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)); the
CLI path remains the chosen call path and the five imports stay final.

## Session capability

The console issues an opaque random token when a session starts and stores its hash and policy.
The launcher gives the token to the agent (for `limes-mcp`) and the gateway. The gateway compares
it in constant time and rejects a missing, wrong, expired or cross-session token.

An opaque token is preferred for the first implementation because there is one gateway per
session and one operator. A signed JWT with an audience and scopes can replace it later without
changing the proxy contract.

On `KiriSocketLauncher::continue_session`, the console issues a fresh token, reloads the policy
and replaces the exited gateway and agent. The old token is not reused.

## Credential lifecycle

- Static key / bearer: console returns the value in a short-lived lease; gateway caches it in
  memory only.
- OAuth2: console owns the refresh token and performs discovery, PKCE, token exchange and
  refresh. Gateway receives only an access token with an expiry.
- On upstream `401`, gateway asks the console once for a fresh access token and retries once.
- If the console is unavailable or refuses the lease, the tool call fails closed. Model calls
  are independent of this path.
- No credential appears in argv, agent environment, catalog, transcript, ledger or ordinary
  logs.

## Catalog

The catalog is generated from the console's MCP policy and mounted read-only at
`/mcp/catalog.json`. It is discovery data, not configuration: the gateway's own copy of the
server URL and credential is authoritative. A tool not present in both the catalog and the
session allowlist is refused.

## Non-goals for v1

- multiuser, tenants or RBAC;
- stdio MCP servers inside the gateway (the gateway must never run a command);
- resources, prompts, sampling, elicitation or roots;
- automatic tool selection, automatic tool chaining or host-side task planning;
- in-loop approval. Security is an environment boundary, not a prompt convention;
- a central fleet-wide MCP gateway.

## Failure modes

| failure | behaviour |
|---|---|
| no/wrong session token | 401 before parsing the MCP body |
| server/tool outside policy | 403, no upstream call |
| console unavailable at first lease | 503, no upstream call |
| cached lease expires and refresh fails | 503, no plaintext fallback |
| upstream 401 with refresh available | one refresh and one retry |
| upstream 401 with no refresh | relay the 401 and ledger it |
| response exceeds cap | 502 `response_too_large`, no partial tool result |
| client disconnects | cancel the upstream request where the transport permits |
| gateway cannot write a strict ledger line | refuse according to `LIMES_AUDIT_STRICT` |

## Freehand invariants

MCP is a capability, not a policy:

- the model decides whether and which tool to call;
- console policy only says which capabilities the session may reach;
- the gateway does not select, chain or approve tools;
- tool results return to the model's own transcript, and the model decides what to do next;
- no MCP feature may add a planner, compactor or approval loop to the harness.

## Consequences

The console becomes the authority for MCP credentials and policy, and the gateway becomes a
small, auditable policy-enforcement point. The console must be reachable from the gateway on an
internal network; on Kiri the session containers and console share a dedicated user-defined
network, and the internal endpoint is never published on the host. The first implementation can
keep the Phase 1 environment fallback behind an explicit compatibility flag, but new deployments
use the console lease.

## Phases

1. Contract, compile baseline and threat model (this ADR).
2. Console registry, encrypted vault, session policy and internal lease API.
3. Gateway capability auth, policy load and credential lease cache.
4. MCP client library: initialize, tools/list, tools/call, Streamable HTTP and SSE.
5. Gateway standard `/mcp/{server}` proxy with refresh-once and bounds.
6. Kiri internal network and continuation token reissue.
7. CLI-first catalog integration and model prompt.
8. End-to-end security tests and verification docs.
9. Separate ADR for a typed host-side tool capability.
